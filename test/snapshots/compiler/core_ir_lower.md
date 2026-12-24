# META
source_lines=4324
stages=DESUGAR,MARK
# SOURCE
import support.symbol_encoding.{encodePair}
import types.symbol_origins.{
  SymbolOrigins, SymbolOrigin(..), CoreSymbolOrigins(..), originKey,
  functionOrigin, singleProgramOrigins
}
-- elaborated-AST → Core IR lowering (STAGE2-DESIGN §2.1).  Consumes the SAME
-- desugared (and, on the typed path, marked + route-stamped) AST the tree-walker
-- consumes, and produces `core_ir.mdk`'s backend-neutral IR.
--
-- The lowering is where the surface→primitive collapse happens (see core_ir.mdk
-- header): `&&`/`||` become short-circuiting `CIf`, `|>` becomes `CApp`, the
-- composition operators become explicit `CLam`s, type annotations are erased,
-- and the typechecker's mutable dispatch `Ref Route` cells are *read out* into
-- immutable `CMethod`/`CDict` nodes.  Everything else is a structural one-to-one
-- map (the IR deliberately stays close to the core AST so the equivalence gate
-- is a clean diff, not a rewrite).

import ir.extern_lower.{lowerExterns, saturateExternCalls}
import ir.core_walk.{patBinders}
import ir.dispatch_reach.{reachProgram}
import ir.core_opt_inline.{InlineReach(..), inlineCallsFor}
import ir.core_opt_devirt.{directSoleImpl}
import ir.core_opt_lift.{liftLocalFunctions}
import ir.core_opt_num_sites.{siteGenericInt}
import ir.core_opt_simplify.{simplifyProgram}
import ir.core_opt_static.{markStaticData}
import ir.core_opt_static_args.{specializeStaticArgs}
import ir.core_opt_wrapper.{rewrapForwards, splitWrappedFunctions}
import ir.let_group.{nestLetGroup}
import ir.occurrence_work.{OccurrenceWork, isAtomicArg, occurrenceWork}
import ir.constructor_facts.{planConstructors, withConstructorPlan}
import ir.core_opt_unfold.{
  inlineTrivialCalls,
  propagateLiteralGlobals,
  renameCapturingLocals,
}
import ir.core_specialize.{
  specializeDictionaries, specializeWithReport, defaultSpecializeBudget
}
import ir.core_pass.{
  CorePass(..), PassConfig(..), PassRun(..), PassFault(..), defaultPassConfig,
  runPasses
}
import frontend.ast.{
  declaredRecordFieldOrders,
  methodLevelConstraints,
  isWildPat,
  variantArity,
  letBindName,
  noBinderId,
  BinderId(..),
  Lit(..),
  Loc(..),
  noDeclLoc,
  Pat(..),
  RecPatField(..),
  Expr(..),
  Arm(..),
  Guard(..),
  DoStmt(..),
  FieldAssign(..),
  LetBind(..),
  FunClause(..),
  Addr(..),
  Decl(..),
  ExternDecl(..),
  hostRows,
  Attr(..),
  Variant(..),
  ConPayload(..),
  Field(..),
  Ty(..),
  Constraint(..),
  IfaceMethod(..),
  MethodDefault(..),
  ImplMethod(..),
  OpPlace(..),
  Route(..),
  TyConOrigin(..),
  ifaceIdentity,
  guardMissName,
  defaultReceiverDict,
  patHasOr,
  orCandidates,
  paramCandidates,
  armCandidates,
  armHasOr,
}
-- B-2.2-e: the ONE route-word mint.  There is no `eval.eval.implKeyOf` mirror:
-- both sides of the dict-word seam call `route_key.implRouteKeyWord` with the
-- impl's own `implOrigin`.
import types.route_key.{
  implRouteKeyWord,
  ifaceWordOf,
  evDictRoutesIn,
  evMethodRoutesIn,
  evSiteHeadIn,
  evSiteScalarIn,
}
import ir.core_ir.{
  CExpr(..),
  MethodEvidence(..),
  isGivenRooted,
  ifaceMethodArityKey,
  ifaceWordOfKey,
  CArm(..),
  CGuard(..),
  CStmt(..),
  CField(..),
  CBind(..),
  CClause(..),
  CImplEntry(..),
  CImplBody(..),
  entryKey,
  ImplSym(..),
  noImplSym,
  CProgram(..),
  DeclFacts(..),
  EntryFact(..),
  MethodResultFact(..),
  noDeclFacts,
  CallMode(..),
  CallSite(..),
  mkApp,
  leadingDictParams,
  CTree(..),
  CTBranch(..),
  CHead(..),
  FailSite(..),
  siteSentinelName,
  mapProgramBinders,
  BinderSite(..),
  obviousRuntimeType,
  withBinderRows,
  LinkedRows(..),
  LinkedInstance(..),
  LinkedMethod(..),
  LinkedTables(..),
  noLinkedRows,
  withLinkedRows,
  entryValueArity,
  entryArityKey,
}
import frontend.desugar.{mapProg, freshBinderId}
import types.runtime_types.{
  BinderRow(..),
  RuntimeType(..),
  binderOrdinal,
  binderRowIn,
  BinderTypeTable,
}
import map as BM
import frontend.marker.{localBoundNames}
import types.disposition.{
  DispositionTable,
  InstanceShape(..),
  emptyDispositionTable,
  ifaceSuperCount,
  inheritorsOf,
}
import types.program_facts.{
  ProgramFacts(..),
}
import types.dispatch_keys.{
  buildCtorToType,
  buildIfaceDispatch,
  tyvarsInArgs,
  headTyconHead,
}
import types.expr_loc.{exprStartLoc, isNoLoc}
import list.{replicate, take, drop, range, sortBy, isSortedBy}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omInsert,
  omHasKey,
  omLookup,
  omFromPairs,
  omFromNames,
  omKeys,
}
import types.private_mangle.{
  externNamesApart,
  injectiveIdent,
  displayCtorName,
}
import support.util.{
  contains,
  listLen,
  allList,
  anyList,
  noneHeadTag,
  isEmptyL,
  isNonEmptyL,
  joinWith,
  reverseL,
  fallthroughName,
}

-- a synthetic binder for the lowered composition operators; constructed
-- directly (never parsed) so the unusual name is harmless.
composeVar : String
composeVar = "$cf"

-- ── expressions ────────────────────────────────────────────────────────────
-- The published answer for a method occurrence, as the IR node carries it.
cmethodOf : String -> (String, Int, Route, List Route, List Route) -> CExpr
cmethodOf name (iface, arity, route, implRoutes, methodRoutes) =
  CMethod name (MethodEvidence iface arity route implRoutes methodRoutes)

lower : ProgramFacts -> Expr -> CExpr
-- A byte literal is its `U8` word: the same constant an in-range `(97 : U8)`
-- is rewritten to, so no later stage learns a new literal.
lower _ (ELit (LByte n)) = CLit (LInt n)
lower _ (ELit l) = CLit l
-- PLAN.md #11: dictPass rewrites every ENumLit to ELit before lowering; this
-- arm is defensive (a non-rewritten path) and lowers to an int constant.
lower _ (ENumLit n _ _) = CLit (LInt n)
-- defensive like the `ENumLit` arm: dictPass rewrites a wide literal to `LU64`.
lower _ (EWideLit hi lo _ _) = CLit (LU64 hi lo)
lower _ (EVar x) = CVar x AGlobal
-- #837: strip the resolve-only binding-id tag; lower exactly as bare EVar.
lower _ (ERef x _) = CVar x AGlobal
lower _ (EVarAt x addr) = CVar x addr
lower facts (app@(EApp f x)) = lowerApp facts (exprStartLoc app) f [x]
lower facts (ELam pats body) =
  let (params, lowered) = orDefaultParams facts pats body
  CLam params lowered
lower facts (ELet site False pat e1 e2)
  | patMayFail pat =
    letDecision facts site pat (lower facts e1) (lower facts e2)
lower facts (ELet _ recFlag pat e1 e2) =
  CLet recFlag (eraseBytePat pat) (lower facts e1) (lower facts e2)
lower facts (ELetGroup binds body) =
  nestLetGroup (map (lowerBind facts) binds) (lower facts body)
lower facts (EMatch scrut arms) =
  lowerMatch facts noDeclLoc (lower facts scrut) arms
lower facts (EIf c t e) = CIf (lower facts c) (lower facts t) (lower facts e)
-- The empty tag means "no scalar tag"; only the `EAnnot (EBinOp …)` arm below sets one.
lower facts (EBinOp op l r _) = lowerBinop facts op l r ""
lower facts (EInfix op l r) =
  mkApp (CVar op AGlobal) [lower facts l, lower facts r]
-- #1739 half A: `!x` lowers to the SAME Core IR node `x.value` does, rather than a
-- `CUnOp "!"` both backends would then need a new arm for.  An unstamped
-- `CFieldAccess _ "value"` already carries Ref-read end-to-end (core_ir_eval,
-- llvm_emit, wasm_emit), so the repurpose costs zero emitter work — and cannot make
-- the two spellings diverge.  The empty record-name stamp matches what
-- `EFieldAccess e "value"` lowers with on a `Ref`: `inferValueField` stamps a head
-- only where the receiver is a record that declares `value`.
lower facts (EUnOp "!" e _) = CFieldAccess (lower facts e) "value" "" (-1)
lower facts (EUnOp op e (OpPlace _ ev)) =
  CUnOp op (lower facts e) (evSiteScalarIn facts.pfEvidence ev) noDeclLoc
lower facts (ETuple es) = CTuple (map (lower facts) es)
lower facts (EListLit es) = CList (map (lower facts) es)
lower facts (EArrayLit es) = CArray (map (lower facts) es)
lower facts (ERangeList lo hi incl) =
  CRangeList (lower facts lo) (lower facts hi) incl
lower facts (ERangeArray lo hi incl) =
  CRangeArray (lower facts lo) (lower facts hi) incl
lower _ (EIndex _ _) = panic "EIndex is desugared to index before lowering"
lower _ (ESlice _ _ _ _) = panic "ESlice is desugared to slice before lowering"
lower facts (EFieldAccess e f ev) =
  CFieldAccess (lower facts e) f (evSiteHeadIn facts.pfEvidence ev) (-1)
lower facts (ERecordCreate name _ fields) =
  CRecord name (map (lowerField facts) fields)
lower facts (ERecordUpdate base fields ev) =
  CRecordUpdate
    (evSiteHeadIn facts.pfEvidence ev)
    (lower facts base)
    (map (lowerField facts) fields)
lower facts (EVariantUpdate con org base fields) =
  variantUpdateDecision
    (exprStartLoc base)
    con
    org
    (lower facts base)
    (map (lowerField facts) fields)
lower facts (EBlock stmts) = CBlock (lowerStmts facts stmts)
-- dictPass wraps a scalar-tagged binop (primitive arithmetic or an allowed
-- comparison tag) in `EAnnot (EBinOp …) (TyCon tag)`; a bare EBinOp
-- carries no tag.  Read the tag into CBinPrim's scalar field so the emitter picks
-- that type's primitive.  Must precede the transparent `EAnnot e _` strip below.
lower facts (EAnnot (EBinOp op l r _) (TyCon { tyConName = tag })) =
  lowerBinop facts op l r tag
lower facts (EAnnot e _) = lower facts e
lower facts (EHeadAnnot e _) = lower facts e
-- dispatch: read the typechecker-filled route — `EMethodAt` still out of its
-- mutable cell, `EDictAt` out of the published evidence table — making it
-- structural + immutable in the IR (slice 5; present so the lowering is total).
-- (instance-`requires` impl dicts — the second ref — are unsupported in the Core
-- IR experiment; drop them, the core_ir fixtures carry no requires-impls)
-- #2705: the occurrence's answer is read from the published evidence table, the
-- same seam `EDictAt` crosses below.
lower facts (EMethodAt name _ ev) =
  cmethodOf name (evMethodRoutesIn facts.pfEvidence ev)
-- A dictionary application of no dictionaries is the plain name: the marker's
-- dict-name set is bare-named, so a definition sharing its name with another
-- module's constrained one reaches here with no routes, and a value global (a CAF)
-- has no function to apply them to.
lower facts (EDictAt name _ ev) = match evDictRoutesIn facts.pfEvidence ev
  [] => CVar name AGlobal
  routes => CDict name routes
-- A located `match` keeps its keyword's span as the trap site of the decision
-- it lowers to, the span the interpreter reports (`eval`'s `ELoc l (EMatch …)`
-- arm); a refutable `let` takes its own site field (the `ELet` arm above).
-- Core expressions carry locations on traps and applications.
lower facts (ELoc l (EMatch scrut arms)) =
  lowerMatch facts l (lower facts scrut) arms
lower facts (ELoc loc (EUnOp "-" e (OpPlace _ ev))) =
  CUnOp "-" (lower facts e) (evSiteScalarIn facts.pfEvidence ev) loc
lower facts (ELoc _ e) = lower facts e
lower facts (EDoOrigin _ e) = lower facts e
lower _ other = panic ("core_ir lower: unsupported node " ++ nodeTag other)

-- Collect a source application spine before lowering its head and arguments.
lowerApp : ProgramFacts -> Loc -> Expr -> List Expr -> CExpr
lowerApp facts loc = go
  where
    go (EApp f x) args = go f (x :: args)
    go (ELoc _ (EApp f x)) args = go f (x :: args)
    go head args =
      let loweredHead = lower facts head
      let lowered = map (lower facts) args
      let site = CallSite CallDynamic False (if isNoLoc loc
        || namesItsCaller loweredHead then
        noDeclLoc
      else
        loc)
      match loweredHead
        CApp f inner _ => CApp f (inner ++ lowered) site
        f => CApp f lowered site

-- An extern only the standard library can name, whose refusal is the fault of
-- the library function's own caller.  Its call carries no location, so a trap in
-- it takes that caller's (`core_opt_inline.inheritCalls`; the VM's call scopes).
namesItsCaller : CExpr -> Bool
namesItsCaller (CVar "stringSliceBytes" _) = True
namesItsCaller _ = False

-- surface binops that are really sugar are lowered to primitive control flow /
-- application here; only the genuinely-primitive ops survive as CBinPrim.
lowerBinop : ProgramFacts -> String -> Expr -> Expr -> String -> CExpr
lowerBinop facts "&&" l r _ =
  CIf (lower facts l) (lower facts r) (CLit (LBool False))
lowerBinop facts "||" l r _ =
  CIf (lower facts l) (CLit (LBool True)) (lower facts r)
lowerBinop facts "|>" l r _ = lower facts (EApp r l)
lowerBinop facts ">>" l r _ = composition facts l r composeLam
lowerBinop facts "<<" l r _ = composition facts l r (g f => composeLam f g)
lowerBinop facts op l r tag =
  CBinPrim op (lower facts l) (lower facts r) tag (exprStartLoc l)

-- An operand of a composition is evaluated once, where the composition is
-- formed, and left operand first; one that is a name or a lambda is a function
-- already.
composition : ProgramFacts -> Expr -> Expr -> (CExpr -> CExpr -> CExpr) -> CExpr
composition facts l r compose = formedFirst "$cl" (lower facts l) (left =>
  formedFirst "$cr" (lower facts r) (compose left))

formedFirst : String -> CExpr -> (CExpr -> CExpr) -> CExpr
formedFirst _ (e@(CVar _ _ | CLam _ _)) body = body e
formedFirst name e body =
  CLet
    False
    (PVar name (Loc "" 0 0 0 0) noBinderId)
    e
    (body (CVar name AGlobal))

-- (f >> g) ≡ \x -> g (f x).  composeLam first second ≡ \x -> second (first x).
composeLam : CExpr -> CExpr -> CExpr
composeLam first second =
  CLam
    [PVar composeVar (Loc "" 0 0 0 0) noBinderId]
    (mkApp second [mkApp first [CVar composeVar AGlobal]])

lowerArm : ProgramFacts -> Arm -> CArm
lowerArm facts (Arm pat guards body) =
  CArm (eraseBytePat pat) (map (lowerGuard facts) guards) (lower facts body)

lowerGuard : ProgramFacts -> Guard -> CGuard
lowerGuard facts (GBool e) = CGBool (lower facts e)
lowerGuard facts (GBind p e) = CGBind (eraseBytePat p) (lower facts e)

-- ── decision-tree match compilation (§2.1) ─────────────────────────────────
-- Compile a `match`'s ordered arms into a CDecision (decision tree) when every
-- arm pattern is tree-able; otherwise emit the ordered-arm CMatch unchanged.
-- The fall-back keeps the proven ordered path for record/range patterns the
-- tree compiler doesn't model — correctness first, the tree captures the win on
-- the constructor/list/tuple/literal matches that dominate the lexer + parser.
-- [site] is the `match` keyword's span, which a miss reports.
lowerMatch : ProgramFacts -> Loc -> CExpr -> List Arm -> CExpr
lowerMatch facts site cscrut rawArms =
  let arms = map (eraseMissPat >> eraseByteArm) rawArms
  lowerMatchErased facts site cscrut arms

lowerMatchErased : ProgramFacts -> Loc -> CExpr -> List Arm -> CExpr
lowerMatchErased facts site cscrut arms
  | any armOr arms =
    let carms = lowerOrArms facts 0 arms
    CDecision cscrut carms (compileArmsC (NoArm site) carms)
  | allList armTreeable arms =
    CDecision cscrut (map (lowerArm facts) arms) (compileArms (NoArm site) arms)
  | otherwise = CMatch cscrut (map (lowerArm facts) arms)

-- A non-recursive `let` whose pattern can miss lowers to a one-arm decision whose
-- miss is E-LET-REFUTE at [site], so a backend tests the whole pattern, nested
-- fields included, through the match machinery.  The refold pass turns it back into
-- the plain `CLet` for every lowering that does not use that check.
letDecision : ProgramFacts -> Loc -> Pat -> CExpr -> CExpr -> CExpr
letDecision facts site rawPat scrut body =
  let pat = eraseBytePat rawPat
  let arms = candidateArms facts 0 (map (p => (p, [])) (orCandidates pat)) body
  CDecision scrut arms (compileArmsC (LetRefuted site) arms)

-- A named-field update `Con { base | .. }` tests the base's constructor once, here:
-- the base is bound to a temporary and a one-arm decision selects the update on
-- `Con`, whose miss is E-VARIANT-UPDATE at [site].  The arm's record pattern is
-- resolved to a positional one by the record-pattern rewrite; before it the arm
-- needs a guard, which routes a miss to the same site.
variantUpdateDecision : Loc ->
  String ->
  TyConOrigin ->
  CExpr ->
  List CField ->
  CExpr
variantUpdateDecision site con org base fields =
  let temp = CVar variantBaseTemp AGlobal
  let arms = [CArm (PRec con org [] False) [] (CVariantUpdate con temp fields)]
  CLet
    False
    (PVar variantBaseTemp (Loc "" 0 0 0 0) noBinderId)
    base
    (CDecision
      temp
      arms
      (compileArmsC (VariantMiss site (displayCtorName con)) arms))

variantBaseTemp : String
variantBaseTemp = "$vu$base"

-- ── or-patterns ──────────────────────────────────────────────────────────────
-- An or-pattern reaches no engine: each arm is expanded into its candidates
-- (`armCandidates`), one matrix row each, before the tree is compiled.  The
-- first candidate is the arm's `CArm`; the others are `CArmAlt`s naming its
-- index, so the body is lowered once and an emitter can emit it once.  The rows
-- keep the arm's order, so a guard that fails under one candidate resumes the
-- tree at the next one (Rust's RFC 2535 rule), and only after the last does
-- control reach the next arm.
armOr : Arm -> Bool
armOr (Arm pat guards _) = armHasOr pat guards

-- [arms] as candidate arms; [n] is the index the first one takes.
lowerOrArms : ProgramFacts -> Int -> List Arm -> List CArm
lowerOrArms _ _ [] = []
lowerOrArms facts n ((Arm pat guards body) :: rest) =
  let cands = armCandidates pat guards
  candidateArms facts n cands (lower facts body)
    ++ lowerOrArms facts (n + listLen cands) rest

-- One arm's candidates, the first holding [body], at index [n] of its list.
candidateArms : ProgramFacts ->
  Int ->
  List (Pat, List Guard) ->
  CExpr ->
  List CArm
candidateArms _ _ [] _ = []
candidateArms facts n ((p, gs) :: more) body =
  CArm p (map (lowerGuard facts) gs) body
    :: map
      (cand => CArmAlt (fst cand) (map (lowerGuard facts) (snd cand)) n)
      more

-- Parameters with or-patterns in them, each replaced by a fresh variable, and
-- the scrutinee and pattern that test them: the one variable against its
-- pattern, or a tuple of the variables against a tuple of their patterns.
orParams : List Pat -> (List Pat, CExpr, Pat)
orParams pats =
  let named = orParamNames 0 pats
  let params = map fst named
  match flatMap snd named
    [(v, p)] => (params, CVar v AGlobal, p)
    tested => (
      params,
      CTuple (map (t => CVar (fst t) AGlobal) tested),
      PTuple (map snd tested),
    )

orParamNames : Int -> List Pat -> List (Pat, List (String, Pat))
orParamNames _ [] = []
orParamNames i (p :: rest)
  | patHasOr p =
    let v = "$or" ++ intToString i
    (PVar v (Loc "" 0 0 0 0) noBinderId, [(v, p)]) :: orParamNames (i + 1) rest
  | otherwise = (p, []) :: orParamNames (i + 1) rest

-- A decision over the candidates of [pat] sharing [body], then [tail]'s arms.
orDecision : ProgramFacts ->
  FailSite ->
  CExpr ->
  Pat ->
  CExpr ->
  List CArm ->
  CExpr
orDecision facts site scrut pat body tail =
  let cands = map (p => (p, [])) (orCandidates pat)
  let arms = candidateArms facts 0 cands body ++ tail
  CDecision scrut arms (compileArmsC site arms)

-- A clause whose parameters hold or-patterns, as the clauses that test them.  A
-- body that can fall through to the next clause (a guarded body) is repeated
-- once per candidate, so a guard that fails under one alternative re-tries the
-- next before the next clause.  Any other body is lowered once, under a
-- decision over fresh parameters whose miss falls through to the next clause.
lowerOrClause : ProgramFacts -> List Pat -> Expr -> List (List Pat, CExpr)
lowerOrClause facts rawPats body =
  lowerErasedClause facts (map eraseBytePat rawPats) body

lowerErasedClause : ProgramFacts -> List Pat -> Expr -> List (List Pat, CExpr)
lowerErasedClause facts pats body
  | any patHasOr pats =
    let lowered = lower facts body
    if cFallsThrough lowered then
      map (ps => (ps, lowered)) (paramCandidates pats)
    else
      let miss =
        CArm PWild [] (mkApp (CVar fallthroughName AGlobal) [CLit LUnit])
      [orTested facts pats lowered [miss]]
  | otherwise = [(pats, lower facts body)]

-- Whether [e] can reach the fall-through sentinel of its own clause: a
-- lambda's body belongs to the lambda.
cFallsThrough : CExpr -> Bool
cFallsThrough (CVar x _) = x == fallthroughName
cFallsThrough (CApp f args _) = cFallsThrough f || any cFallsThrough args
cFallsThrough (CIf c t f) =
  cFallsThrough c || cFallsThrough t || cFallsThrough f
cFallsThrough (CLet _ _ e1 e2) = cFallsThrough e1 || cFallsThrough e2
cFallsThrough (CLetGroup _ b) = cFallsThrough b
cFallsThrough (CBlock stmts) = any stmtFallsThrough stmts
cFallsThrough (CDecision scrut arms _) =
  cFallsThrough scrut || any armFallsThrough arms
cFallsThrough (CMatch scrut arms) =
  cFallsThrough scrut || any armFallsThrough arms
cFallsThrough (CLit _ | CLam _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _ | CStatic _) =
  False

stmtFallsThrough : CStmt -> Bool
stmtFallsThrough (CSExpr e) = cFallsThrough e
stmtFallsThrough (CSLet _ _ e) = cFallsThrough e
stmtFallsThrough (CSAssign _ e) = cFallsThrough e

armFallsThrough : CArm -> Bool
armFallsThrough (CArm _ gs b) = any guardFallsThrough gs || cFallsThrough b
armFallsThrough (CArmAlt _ gs _) = any guardFallsThrough gs

guardFallsThrough : CGuard -> Bool
guardFallsThrough (CGBool e) = cFallsThrough e
guardFallsThrough (CGBind _ e) = cFallsThrough e

-- Whether a `let` pattern can fail to match, judged by its shape alone: any
-- constructor, list or literal (other than `()`) in it.  A tuple of variables
-- cannot, and keeps the plain `CLet`.
patMayFail : Pat -> Bool
patMayFail PWild = False
patMayFail (PVar _ _ _) = False
patMayFail (PLit LUnit) = False
patMayFail (PAs _ _ _ p) = patMayFail p
patMayFail (PTuple ps) = anyList patMayFail ps
patMayFail (PLit _ | PCon _ _ _ | PCons _ _ | PList _ | POr _ | PRng _ _ _ | PRec _ _ _ _ | PAnn _ _) =
  True

-- A block's statements.  A refutable `let` takes the rest of the block as its
-- decision's body, so the block ends with that decision; a refutable `let` that
-- ends the block gets the empty block as its body, the Unit a last `let` yields
-- (the refold pass reads both back).
lowerStmts : ProgramFacts -> List DoStmt -> List CStmt
lowerStmts _ [] = []
lowerStmts facts ((DoLet _ False pat e site) :: rest)
  | patMayFail pat = [
    CSExpr
      (letDecision
        facts
        site
        pat
        (lower facts e)
        (CBlock (lowerStmts facts rest))),
  ]
lowerStmts facts (s :: rest) = lowerStmt facts s :: lowerStmts facts rest

armTreeable : Arm -> Bool
armTreeable (Arm pat _ _) = treeablePat pat

-- a pattern is tree-able if it is built only from constructors / lists / tuples
-- / literals / vars / wildcards / as-patterns / record / range patterns.
-- PRng and PRec canonicalize to PWild in the matrix (see canonPat); arms
-- containing them are marked as "needs guard" (patNeedsGuard) so the tree
-- emits CTGuard leaves that fall through on matchPat failure, preserving the
-- ordered semantics exactly.
treeablePat : Pat -> Bool
treeablePat PWild = True
treeablePat (PVar _ _ _) = True
treeablePat (PLit _) = True
treeablePat (PCon _ _ args) = allList treeablePat args
treeablePat (PCons h t) = treeablePat h && treeablePat t
treeablePat (PList ps) = allList treeablePat ps
treeablePat (PTuple ps) = allList treeablePat ps
treeablePat (PAs _ _ _ p) = treeablePat p
treeablePat (PRng _ _ _) = True
treeablePat (PRec _ _ _ _) = True
treeablePat (POr ps) = allList treeablePat ps
treeablePat (PAnn _ _) = False

compileArms : FailSite -> List Arm -> CTree
compileArms site arms =
  compileTree site (map armHasGuard arms) (initialRows arms 0)

-- an arm whose pattern (recursively) contains PRng or PRec may not match the
-- scrutinee at the leaf even though the matrix treated it as a wildcard — the
-- tree leaf must therefore be a CTGuard (fall-through on matchPat failure) rather
-- than a CTLeaf (which assumes the pattern is guaranteed to match the scrutinee).
armHasGuard : Arm -> Bool
armHasGuard (Arm pat gs _) = isNonEmptyL gs || patNeedsGuard pat

-- Whether a leaf that selects this pattern must test it again: the matrix saw a
-- wildcard where the pattern can still miss.
export
patNeedsGuard : Pat -> Bool
patNeedsGuard (PRng _ _ _) = True
patNeedsGuard (PRec _ _ _ _) = True
patNeedsGuard (PCon _ _ args) = anyList patNeedsGuard args
patNeedsGuard (PCons h t) = patNeedsGuard h || patNeedsGuard t
patNeedsGuard (PList ps) = anyList patNeedsGuard ps
patNeedsGuard (PTuple ps) = anyList patNeedsGuard ps
patNeedsGuard (PAs _ _ _ p) = patNeedsGuard p
patNeedsGuard (POr _) = True
patNeedsGuard (PVar _ _ _ | PWild | PLit _ | PAnn _ _) = False

-- one matrix row per arm: its (canonicalised) pattern as a single column, paired
-- with the arm's index (the leaves carry it back to the original CArm).
initialRows : List Arm -> Int -> List (List Pat, Int)
initialRows [] _ = []
initialRows ((Arm pat _ _) :: rest) i =
  ([canonPat pat], i) :: initialRows rest (i + 1)

-- ── the Maranget recursion, emitting a tree (mirrors exhaust.mdk's matrix ops,
-- re-implemented here over index-carrying rows since exhaust's are stage-local).
-- Always discriminates the leftmost column; a row's index rides along through
-- specialization so the leaf knows which arm it selected.
-- exported for the LLVM backend (slice 7): arg-position dispatch coalesces an
-- impl method's clauses into a decision tree via this same Maranget compiler —
-- the backend-neutral transform Axis-1 designates as shared by both backends
-- (only leaf emission differs: bytecode SWITCH vs LLVM switch/br).
-- The `List Bool` is indexed BY ARM INDEX, and the recursion looks a leaf's arm
-- up in it — which, as a list, cost O(i) per leaf and O(N²) over an N-arm match
-- (per-leaf list indexing; see `guardSet`).  The exported entry
-- keeps the caller-facing `List Bool` and converts it ONCE, at the top, into the
-- membership set the recursion actually threads.
-- [site] is what every miss leaf of the tree raises.
export
compileTree : FailSite -> List Bool -> List (List Pat, Int) -> CTree
compileTree site guards rows =
  withFailSite site (compileTreeG (guardSet 0 guards omEmpty) rows)

-- [t] with every miss leaf raising [site].
withFailSite : FailSite -> CTree -> CTree
withFailSite site (CTFail _) = CTFail site
withFailSite _ (CTLeaf i) = CTLeaf i
withFailSite site (CTGuard i t) = CTGuard i (withFailSite site t)
withFailSite site (CTSwitch bs d) =
  CTSwitch (map (failSiteBranch site) bs) (withFailSite site d)
withFailSite site (CTDrop t) = CTDrop (withFailSite site t)

failSiteBranch : FailSite -> CTBranch -> CTBranch
failSiteBranch site (CTBranch h t) = CTBranch h (withFailSite site t)

-- The site [t]'s misses raise (every miss leaf of one tree carries the same one);
-- an unlocated `NoArm` when it has none.
treeFailSite : CTree -> FailSite
treeFailSite t = match treeFailSiteOpt t
  Some s => s
  None => NoArm noDeclLoc

treeFailSiteOpt : CTree -> Option FailSite
treeFailSiteOpt (CTFail s) = Some s
treeFailSiteOpt (CTLeaf _) = None
treeFailSiteOpt (CTGuard _ t) = treeFailSiteOpt t
treeFailSiteOpt (CTSwitch bs d) = match firstBranchFailSite bs
  Some s => Some s
  None => treeFailSiteOpt d
treeFailSiteOpt (CTDrop t) = treeFailSiteOpt t

firstBranchFailSite : List CTBranch -> Option FailSite
firstBranchFailSite [] = None
firstBranchFailSite ((CTBranch _ t) :: rest) = match treeFailSiteOpt t
  Some s => Some s
  None => firstBranchFailSite rest

-- Guarded ARM INDICES as an `OrdMap Unit` membership set: O(log N) per leaf
-- lookup where the `List Bool` walk was O(arm index).  Built once per
-- `compileTree` entry (twice per match at most — see `compileArms`), never
-- inside the recursion.  `nthBool guards i` was `False` for any `i` past the
-- list's end, so an index absent from the set reads exactly as it did.
guardSet : Int -> List Bool -> OrdMap Unit -> OrdMap Unit
guardSet _ [] acc = acc
guardSet i (True :: rest) acc =
  guardSet (i + 1) rest (omInsert (intToString i) () acc)
guardSet i (False :: rest) acc = guardSet (i + 1) rest acc

compileTreeG : OrdMap Unit -> List (List Pat, Int) -> CTree
compileTreeG _ [] = CTFail (NoArm noDeclLoc)
compileTreeG guards (row :: rest) = compileRows guards row rest (row :: rest)

compileRows : OrdMap Unit ->
  (List Pat, Int) ->
  List (List Pat, Int) ->
  List (List Pat, Int) ->
  CTree
compileRows guards (pats, i) rest rows
  | allWild pats = leafOrGuard guards i rest
  | anyList rowHasCon rows = buildConSwitch guards rows
  | anyList rowHasLit rows = buildLitSwitch guards rows
  | otherwise = CTDrop (compileTreeG guards (map dropHead rows))

-- the first (highest-priority still-viable) row matches everything reaching
-- here: a guarded clause becomes a CTGuard whose failure resumes at `rest`; an
-- unguarded one terminates (later rows are unreachable, exactly as ordered).
leafOrGuard : OrdMap Unit -> Int -> List (List Pat, Int) -> CTree
leafOrGuard guards i rest
  | omHasKey (intToString i) guards = CTGuard i (compileTreeG guards rest)
  | otherwise = CTLeaf i

-- #408: the switch's rows are bucketed by head in ONE pass and each branch is
-- handed its OWN rows, rather than every branch re-filtering the whole matrix.
-- Calling `specializeCon c a rows` once per distinct head instead has each
-- of those calls scan all N rows — O(N²) for an N-arm match over an N-ctor
-- type.  That cost is pure instruction count (each miss is an alloc-free
-- `c2 == c`), so it is invisible to both the op arm and the alloc arm of
-- perf_scaling and only surfaced once diff_compiler_stage_ir_scaling.sh graded
-- per-stage Callgrind Ir.  See `conBuckets` for the wildcard/ordering argument.
buildConSwitch : OrdMap Unit -> List (List Pat, Int) -> CTree
buildConSwitch guards rows =
  let buckets = conBuckets 0 rows omEmpty
  let wilds = wildTailRows 0 rows
  CTSwitch
    (map (conBranch guards buckets wilds) (distinctConHeads rows))
    (compileTreeG guards (defaultMatrix rows))

conBranch : OrdMap Unit ->
  OrdMap (List (Int, (List Pat, Int))) ->
  List (Int, (List Pat, Int)) ->
  (String, Int) ->
  CTBranch
conBranch guards buckets wilds (c, a) =
  CTBranch
    (decodeHead c a)
    (compileTreeG
      guards
      (mergeByOrd (reverseL (bucketRows c buckets)) (map (padWildRow a) wilds)))

buildLitSwitch : OrdMap Unit -> List (List Pat, Int) -> CTree
buildLitSwitch guards rows =
  let buckets = litBuckets 0 rows omEmpty
  let wilds = wildTailRows 0 rows
  CTSwitch
    (map (litBranch guards buckets wilds) (distinctLits rows))
    (compileTreeG guards (defaultMatrix rows))

-- Literal heads have arity 0, so a wildcard row contributes its tail unpadded —
-- exactly what the old `specLitRow _ (PWild::rest, i) = Some (rest, i)` did.
litBranch : OrdMap Unit ->
  OrdMap (List (Int, (List Pat, Int))) ->
  List (Int, (List Pat, Int)) ->
  Lit ->
  CTBranch
litBranch guards buckets wilds l =
  CTBranch
    (HLit l)
    (compileTreeG
      guards
      (mergeByOrd (reverseL (bucketRows (litKey l) buckets)) wilds))

-- map a canonical constructor name + arity to the runtime head the evaluator
-- tests with (the synthetic list/tuple/unit names canonPat introduced map back
-- to their real Value shapes; everything else is a plain named constructor).
-- The built-in forms key off RESERVED synthetic names (`__cons__`/`__nil__`/
-- `__unit__`/`__tuple__`, all un-writable as user ctors) — NOT the user-facing
-- `Cons`/`Nil`/`Unit`. A user `data T = Cons … | Nil` therefore lowers its
-- ctors to `HCon "Cons"`/`HCon "Nil"` (→ VCon shapes), not the built-in list
-- heads; aliasing the two was a silent ceval miscompile (decodeHead bug).
decodeHead : String -> Int -> CHead
decodeHead "__cons__" _ = HCons
decodeHead "__nil__" _ = HNil
decodeHead "__unit__" _ = HUnit
decodeHead "__tuple__" a = HTuple a
decodeHead c a = HCon c a

-- ── canonical patterns for the matrix (mirror exhaust.mdk's desugarPat) ─────
-- Var → wildcard; lists → reserved __cons__/__nil__ chains; tuples → __tuple__;
-- Unit literal → reserved __unit__; Bool literals → True/False nullary ctors —
-- so specialization is uniform. The list/unit forms use RESERVED synthetic names
-- (not the user-facing `Cons`/`Nil`/`Unit`) so a user ctor of the same name can't
-- alias the built-in head. Only tree-able patterns reach here (PRng/PRec gated).
tupleName : String
tupleName = "__tuple__"

-- reserved synthetic head names for the built-in list/unit forms. Like
-- `tupleName`, these are un-writable as user constructors (lower-case + leading
-- `__`), so a user ctor literally named `Cons`/`Nil`/`Unit` keeps its own name
-- through the matrix and lowers to `HCon`, never the built-in list/unit heads.
consName : String
consName = "__cons__"

nilName : String
nilName = "__nil__"

unitName : String
unitName = "__unit__"

-- A byte literal pattern is its `U8` word, like the expression `lower` gives the
-- same literal, so no matrix, decision tree or engine sees `LByte`.  A pattern
-- enters Core IR through `lowerOrClause` (clauses, impl methods), `lowerErasedClause`
-- (interface defaults), `orDefaultParams` (lambdas), `letDecision`/`CLet`, `lowerArm` or `lowerGuard`;
-- each of those erases through here, and a new entry must too.
eraseBytePat : Pat -> Pat
eraseBytePat (PLit (LByte n)) = PLit (LInt n)
eraseBytePat (PCon c org ps) = PCon c org (map eraseBytePat ps)
eraseBytePat (PCons h t) = PCons (eraseBytePat h) (eraseBytePat t)
eraseBytePat (PTuple ps) = PTuple (map eraseBytePat ps)
eraseBytePat (PList ps) = PList (map eraseBytePat ps)
eraseBytePat (PAs x l bid p) = PAs x l bid (eraseBytePat p)
eraseBytePat (POr ps) = POr (map eraseBytePat ps)
eraseBytePat (PRng lo hi incl) = PRng (eraseByteLit lo) (eraseByteLit hi) incl
eraseBytePat (PRec n org fs open) = PRec n org (map eraseBytePatField fs) open
eraseBytePat (p@(PLit _ | PVar _ _ _ | PWild | PAnn _ _)) = p

eraseBytePatField : RecPatField -> RecPatField
eraseBytePatField (RecPatField n l bid sub) =
  RecPatField n l bid (map eraseBytePat sub)

eraseByteLit : Lit -> Lit
eraseByteLit (LByte n) = LInt n
eraseByteLit l = l

-- The variable of a guard's miss arm binds nothing the body reads.
eraseMissPat : Arm -> Arm
eraseMissPat (arm@(Arm (PVar name _ _) guards body)) =
  if name == guardMissName then Arm PWild guards body else arm
eraseMissPat arm = arm

eraseByteArm : Arm -> Arm
eraseByteArm (Arm pat guards body) =
  Arm (eraseBytePat pat) (map eraseByteGuard guards) body

eraseByteGuard : Guard -> Guard
eraseByteGuard (GBind p e) = GBind (eraseBytePat p) e
eraseByteGuard g = g

-- exported for the LLVM backend (slice 7): impl-method clauses are canonicalised
-- into the matrix form before `compileTree` (same as `initialRows` does for match
-- arms) — part of the shared backend-neutral decision-tree pass (Axis-1).
export
canonPat : Pat -> Pat
canonPat (PVar _ _ _) = PWild
canonPat PWild = PWild
canonPat (PLit (LBool True)) = PCon "True" OriginBuiltin []
canonPat (PLit (LBool False)) = PCon "False" OriginBuiltin []
canonPat (PLit LUnit) = PCon unitName OriginBuiltin []
canonPat (PLit l) = PLit l
canonPat (PTuple ps) = PCon tupleName OriginBuiltin (map canonPat ps)
canonPat (PCon c org args) = PCon c org (map canonPat args)
canonPat (PCons h t) = PCon consName OriginBuiltin [canonPat h, canonPat t]
canonPat (PList []) = PCon nilName OriginBuiltin []
canonPat (PList (h :: r)) =
  PCon consName OriginBuiltin [canonPat h, canonPat (PList r)]
canonPat (PAs _ _ _ p) = canonPat p
canonPat (PRng _ _ _) = PWild
canonPat (PRec _ _ _ _) = PWild
-- Lowering expands an or-pattern into candidates before any matrix is built;
-- were one to reach it, a wildcard re-tested at a guarded leaf
-- (`patNeedsGuard`) would still select the right arm.
canonPat (POr _) = PWild
canonPat (PAnn p _) = canonPat p

-- ── matrix predicates / column analysis ────────────────────────────────────
allWild : List Pat -> Bool
allWild ps = allList isWildPat ps

rowHasCon : (List Pat, Int) -> Bool
rowHasCon ((PCon _ _ _) :: _, _) = True
rowHasCon _ = False

rowHasLit : (List Pat, Int) -> Bool
rowHasLit ((PLit _) :: _, _) = True
rowHasLit _ = False

dropHead : (List Pat, Int) -> (List Pat, Int)
dropHead (_ :: ps, i) = (ps, i)
dropHead ([], i) = ([], i)

-- distinct head constructors present in column 0, first-seen order, each with
-- its arity (uniform per name in a well-typed column).
distinctConHeads : List (List Pat, Int) -> List (String, Int)
distinctConHeads rows = dedupHeads (colHeads rows) omEmpty

colHeads : List (List Pat, Int) -> List (String, Int)
colHeads [] = []
colHeads (((PCon c _ args) :: _, _) :: rest) =
  (c, listLen args) :: colHeads rest
colHeads (_ :: rest) = colHeads rest

-- First-seen dedup by constructor name.  `seen` is an `OrdMap`-backed membership
-- set (O(log n) test/insert) rather than a growing `List` scanned with `contains`
-- per head — that scan was O(arms^2) on an N-arm match over an N-ctor type (#960).
-- The output is still built at each head's FIRST occurrence, recursing on `rest`
-- unchanged, so first-occurrence ordering is byte-identical to the old list form.
dedupHeads : List (String, Int) -> OrdMap Unit -> List (String, Int)
dedupHeads [] _ = []
dedupHeads ((c, a) :: rest) seen
  | omHasKey c seen = dedupHeads rest seen
  | otherwise = (c, a) :: dedupHeads rest (omInsert c () seen)

distinctLits : List (List Pat, Int) -> List Lit
distinctLits rows = dedupLits (colLits rows) omEmpty

colLits : List (List Pat, Int) -> List Lit
colLits [] = []
colLits (((PLit l) :: _, _) :: rest) = l :: colLits rest
colLits (_ :: rest) = colLits rest

-- First-seen dedup of the column's literal heads.  Mirrors #960's `dedupHeads`
-- fix: the old `seen` List scanned with `anyList (l == _)` per literal was
-- O(arms^2) on an N-arm literal match (a lexer/opcode/state-machine dispatch),
-- and — unlike `dedupHeads`' `contains` — the scan used the UNcounted `anyList`
-- AND each `Eq Lit` compare allocated, so the quadratic was invisible to the op
-- arm yet superlinear in allocation (#970).  `seen` is now an `OrdMap Unit`
-- membership set keyed by `litKey` (an injective, Eq-exact string render of the
-- literal): O(log n) test/insert.  The output is still built at each literal's
-- FIRST occurrence, recursing on `rest` unchanged, so first-occurrence order —
-- and therefore the emitted literal-switch — is byte-identical to the old form.
dedupLits : List Lit -> OrdMap Unit -> List Lit
dedupLits [] _ = []
dedupLits (l :: rest) seen =
  let k = litKey l
  match omHasKey k seen
    True => dedupLits rest seen
    False => l :: dedupLits rest (omInsert k () seen)

-- A total, injective, Eq-exact string key for a match-column literal.  Each
-- constructor gets a distinct one-char tag, so keys can never collide ACROSS
-- constructors (the tag partitions the space); WITHIN a constructor the render
-- is injective, so `litKey a == litKey b`  iff  `a == b` (derived `Eq Lit`) —
-- exactly the membership test the old `anyList (l == _)` performed, preserving
-- dedup semantics.  Float note: -0.0 is normalised to +0.0 (they are `Eq`-equal
-- and the old `==` deduped them); NaN cannot be written as a pattern literal so
-- its `NaN /= NaN` edge is unreachable here.  LBool/LUnit are canonicalised to
-- constructors before lowering (see `canonPat`), so those arms never reach this
-- function but are kept total.
litKey : Lit -> String
litKey (LInt n) = "i" ++ intToString n
litKey (LChar c) = "c" ++ c
litKey (LByte n) = "y" ++ intToString n
litKey (LString s) = "s" ++ s
litKey (LFloat f) = "f" ++ floatToString (normLitZero f)
litKey (LBool True) = "bT"
litKey (LBool False) = "bF"
litKey LUnit = "u"
litKey (LU64 hi lo) = "w\{intToString hi}.\{intToString lo}"
litKey (LI64 hi lo) = "i\{intToString hi}.\{intToString lo}"

-- collapse -0.0 to +0.0 so the float key matches `Eq Lit` (which treats them
-- equal); a no-op for every other value.
normLitZero : Float -> Float
normLitZero f = if f == 0.0 then 0.0 else f

-- ── matrix specialization / default (over index-carrying rows) ─────────────
filterMapRows : ((List Pat, Int) -> Option (List Pat, Int)) ->
  List (List Pat, Int) ->
  List (List Pat, Int)
filterMapRows _ [] = []
filterMapRows f (r :: rest) = match f r
  Some r2 => r2 :: filterMapRows f rest
  None => filterMapRows f rest

-- ── one-pass matrix bucketing, replacing the per-branch rescan (#408) ───────
--
-- A `specializeCon c a rows` that `filterMapRows` over the WHOLE matrix,
-- called once per distinct head by `buildConSwitch` — with `specializeLit` mirroring it
-- for literal switches — is replaced by a single bucketing pass whose
-- result is read once per branch, so lowering an N-arm switch is O(N log N)
-- instead of O(N²).
--
-- THE ORDERING/WILDCARD ARGUMENT.  `specializeCon c a` kept, IN MATRIX ROW
-- ORDER: (1) each `PCon c` row, head replaced by its fields; (2) each `PWild`
-- row, head replaced by `a` wildcards.  Pattern priority is positional, so that
-- relative order is observable — it decides which arm a value selects, and the
-- emitted `CTSwitch` is graded byte-identical.  A wildcard row belongs to EVERY
-- branch, so buckets alone cannot reproduce it (this is the same subtlety
-- `exhaust.mdk`'s `usefulCovered` documents, where it is handled by falling back
-- to the rescan).  Here it is handled instead, because a trailing `_ =>` arm on
-- a wide match is common enough that a fallback would leave the quadratic in
-- place for it: every row is tagged with its ORDINAL in the matrix on the way
-- into its bucket, wildcard tails are collected once in the same numbering, and
-- a branch re-interleaves its bucket with the (padded) wildcard rows by ordinal.
-- The merge therefore reproduces the filter's order exactly, by construction,
-- and costs O(bucket + wildcards) per branch — proportional to the rows that
-- branch actually receives.
--
-- Branch ORDER is untouched: `distinctConHeads`/`distinctLits` still mint it,
-- unchanged, in first-seen row order.

-- A bucket's rows, or none.  Buckets are built by prepending, so a bucket reads
-- back in reverse row order and is `reverseL`'d at the branch (as in
-- `exhaust.mdk`'s `headBuckets`).
bucketRows : String ->
  OrdMap (List (Int, (List Pat, Int))) ->
  List (Int, (List Pat, Int))
bucketRows k m = optionOr [] (omLookup k m)

pushBucket : String ->
  (Int, (List Pat, Int)) ->
  OrdMap (List (Int, (List Pat, Int))) ->
  OrdMap (List (Int, (List Pat, Int)))
pushBucket k r m = omInsert k (r :: bucketRows k m) m

-- Rows grouped by column-0 constructor, head stripped to `args ++ rest` — i.e.
-- exactly the rows `specializeCon c` kept, for every `c` at once.  Non-`PCon`
-- rows (wildcards, literals, empty) still consume an ordinal so the numbering
-- stays aligned with `wildTailRows`.
conBuckets : Int ->
  List (List Pat, Int) ->
  OrdMap (List (Int, (List Pat, Int))) ->
  OrdMap (List (Int, (List Pat, Int)))
conBuckets _ [] acc = acc
conBuckets k (((PCon c _ args) :: rest, i) :: more) acc =
  conBuckets (k + 1) more (pushBucket c (k, (args ++ rest, i)) acc)
conBuckets k (_ :: more) acc = conBuckets (k + 1) more acc

-- The literal mirror.  Keyed by `litKey`, which is injective and `Eq`-exact, so
-- two literals share a bucket exactly when the old `litEq` compare accepted them
-- (`distinctLits` already deduped its heads by the same key).  That also retires
-- `litEq`: #970's O(arms²) allocating compares are gone with the rescan itself,
-- since a row is now keyed ONCE rather than compared once per distinct literal.
litBuckets : Int ->
  List (List Pat, Int) ->
  OrdMap (List (Int, (List Pat, Int))) ->
  OrdMap (List (Int, (List Pat, Int)))
litBuckets _ [] acc = acc
litBuckets k (((PLit l) :: rest, i) :: more) acc =
  litBuckets (k + 1) more (pushBucket (litKey l) (k, (rest, i)) acc)
litBuckets k (_ :: more) acc = litBuckets (k + 1) more acc

-- Column-0 wildcard rows, head stripped, tagged with the same ordinals
-- `conBuckets`/`litBuckets` assign.  The head's replacement wildcards are added
-- per branch by `padWildRow`, since the count is the branch's own arity.
wildTailRows : Int -> List (List Pat, Int) -> List (Int, (List Pat, Int))
wildTailRows _ [] = []
wildTailRows k ((PWild :: rest, i) :: more) =
  (k, (rest, i)) :: wildTailRows (k + 1) more
wildTailRows k (_ :: more) = wildTailRows (k + 1) more

padWildRow : Int -> (Int, (List Pat, Int)) -> (Int, (List Pat, Int))
padWildRow arity (k, (ps, i)) = (k, (replicate arity PWild ++ ps, i))

-- Interleave a branch's own rows with the wildcard rows by ordinal, restoring
-- matrix row order and dropping the tags.  Ordinals are unique (one per matrix
-- row) and both inputs are ascending, so this is a total, order-exact merge.
mergeByOrd : List (Int, (List Pat, Int)) ->
  List (Int, (List Pat, Int)) ->
  List (List Pat, Int)
mergeByOrd [] ys = map untagRow ys
mergeByOrd xs [] = map untagRow xs
mergeByOrd ((ka, ra) :: xs) ((kb, rb) :: ys) =
  if ka < kb then
    ra :: mergeByOrd xs ((kb, rb) :: ys)
  else
    rb :: mergeByOrd ((ka, ra) :: xs) ys

untagRow : (Int, (List Pat, Int)) -> (List Pat, Int)
untagRow (_, r) = r

-- the default matrix: rows whose head is a wildcard (head dropped); used for the
-- switch's default branch and (when column 0 is all wildcards) CTDrop.
defaultMatrix : List (List Pat, Int) -> List (List Pat, Int)
defaultMatrix rows = filterMapRows defRow rows

defRow : (List Pat, Int) -> Option (List Pat, Int)
defRow (PWild :: rest, i) = Some (rest, i)
defRow _ = None

-- ── small local helpers ────────────────────────────────────────────────────

lowerField : ProgramFacts -> FieldAssign -> CField
lowerField facts (FieldAssign k e) = CField k (-1) (lower facts e)

lowerBind : ProgramFacts -> LetBind -> CBind
lowerBind facts (LetBind name clauses site bid) =
  CBind name (flatMap (lowerClause facts) clauses) site bid

lowerClause : ProgramFacts -> FunClause -> List CClause
lowerClause facts (FunClause pats body) = lowerClauses facts pats body

lowerClauses : ProgramFacts -> List Pat -> Expr -> List CClause
lowerClauses facts pats body =
  map (c => CClause (fst c) (snd c)) (lowerOrClause facts pats body)

lowerStmt : ProgramFacts -> DoStmt -> CStmt
lowerStmt facts (DoExpr e) = CSExpr (lower facts e)
lowerStmt facts (DoLet _ recFlag pat e _) =
  CSLet recFlag (eraseBytePat pat) (lower facts e)
lowerStmt facts (DoAssign x e) = CSAssign x (lower facts e)
lowerStmt _ _ = panic "core_ir lower: unsupported block statement"

-- ── programs ───────────────────────────────────────────────────────────────
-- Coalesce top-level multi-clause `DFunDef`s into one CBind per name (preserving
-- first-appearance order, exactly as eval.mdk's funGroupNames), gather the ctor
-- arity + ctor→type tables.
--
-- This form lowers WITHOUT the typechecker's disposition table, for the untyped
-- probes (`core_ir_main`, `core_ir_prelude_main`, `core_ir_run_main`,
-- `core_ir_roundtrip_main`, `core_ir_dump_main`, the snapshot tool's CORE_IR
-- section).  It cannot see an inherited default: which instance inherits which
-- default is instance identity, and only elaboration establishes that.  An impl that
-- leaves a method to its interface's default therefore gets no body for it here.  A
-- driver that typechecks lowers through `lowerTypedProgramWith`.
--
-- Evidence and binder rows are read from [facts].
export
lowerProgramWithFacts : ProgramFacts -> List Decl -> CProgram
lowerProgramWithFacts facts prog =
  programOrPanic (lowerProgramWithFactsConfigured defaultPassConfig facts prog)

-- `lowerProgramWithFacts` as a pass run under [config]: lint findings and
-- requested dumps come back with the program.
export
lowerProgramWithFactsConfigured : PassConfig ->
  ProgramFacts ->
  List Decl ->
  PassRun
lowerProgramWithFactsConfigured config facts prog =
  runPasses
    config
    PassCtx {
      pcFacts = facts,
      pcDecls = prog,
      pcSited = prog,
      pcLowering = UntypedLowering,
      pcFieldOrders = [],
      pcNoInline = [],
      pcWholeProgram = False,
      pcInterpreted = False,
      pcJitted = False,
      pcClosedRoots = None,
      pcLinked = noLinkedRows,
      pcEntries = [],
    }
    interpPasses
    (lowerProgramWith facts None [] noLinkedRows prog)

-- Lowering after an elaboration, against the table it published.  Refuses (panics)
-- when none was published instead of silently lowering every inherited default away.
export
lowerTypedProgramWith : ProgramFacts -> List Decl -> CProgram
lowerTypedProgramWith facts prog =
  programOrPanic (lowerTypedProgramConfigured defaultPassConfig facts prog)

-- `lowerTypedProgramWith` as a pass run under [config].
export
lowerTypedProgramConfigured : PassConfig -> ProgramFacts -> List Decl -> PassRun
lowerTypedProgramConfigured config facts prog =
  let dispositions =
    optionOrPanic
      "disposition table: no elaboration has published one"
      facts.pfDispositions
  runPasses
    config
    PassCtx {
      pcFacts = facts,
      pcDecls = prog,
      pcSited = prog,
      pcLowering = TypedLowering,
      pcFieldOrders = [],
      pcNoInline = [],
      pcWholeProgram = False,
      pcInterpreted = False,
      pcJitted = False,
      pcClosedRoots = None,
      pcLinked = noLinkedRows,
      pcEntries = [],
    }
    interpPasses
    (lowerProgramWith facts (Some dispositions) [] noLinkedRows prog)

-- [dispositions] is the typechecker's table for [prog] (`None` for an untyped
-- probe; see `lowerProgramWithFacts`).  Refutable lets are still one-arm decisions here
-- (`letDecision`); each public lowering decides which of them to keep, and ends
-- with `finishPasses`.  An instance [linked] names is the library's, so none of
-- its inherited defaults is lowered here.
lowerProgramWith : ProgramFacts ->
  Option DispositionTable ->
  List (String, String, String) ->
  LinkedRows ->
  List Decl ->
  CProgram
lowerProgramWith facts dispositions pins linked prog =
  let origins = originsFor facts prog
  let groups = lowerGroupsRaw facts prog
  let ctorTypes = buildCtorToType prog
  let impls =
    lowerImplsRaw
      facts
      (buildIfaceDispatch prog)
      (instanceReqCounts prog)
      (declaredMethodArities prog)
      dispositions
      (heirsOf linked prog)
      prog
  let symbols = projectOrigins origins groups ctorTypes impls
  stampImplSymbolsWith
    (isSome linked.linkedUnit)
    pins
    (CProgram groups (ctorArities prog) ctorTypes impls (methodContextSlotCounts
      prog) { noDeclFacts |
      factSymbolOrigins = Some symbols,
    })

-- ── which refutable lets keep their decision (see `letDecision`) ─────────────
-- The emitting lowering (`lowerProgramEmitWith`, both backends) tests a refutable `let`
-- through its decision; every other consumer gets the plain `CLet`/`CSLet` back,
-- unchanged.  The decision is kept only where the pattern can really miss, by the
-- program's constructor table, so a `let` on a single-constructor type keeps its
-- unchecked destructure.

-- A `let` pattern the decision is kept for; `noLetCheck` keeps none.
noLetCheck : Pat -> Bool
noLetCheck _ = False

-- [p] can miss a value of its type: a constructor with a sibling (or one the table
-- does not know), a list, or a literal other than `()`, anywhere in it.  A record
-- pattern still unresolved after `rewriteProgramRecPats` keeps the plain `let`.
patCanMiss : OrdMap Bool -> Pat -> Bool
patCanMiss _ PWild = False
patCanMiss _ (PVar _ _ _) = False
patCanMiss _ (PLit LUnit) = False
patCanMiss _ (PLit _) = True
patCanMiss sib (PAs _ _ _ p) = patCanMiss sib p
patCanMiss sib (PTuple ps) = anyList (patCanMiss sib) ps
patCanMiss sib (PCon c _ ps) =
  ctorHasSibling sib c || anyList (patCanMiss sib) ps
patCanMiss _ (PRec _ _ _ _) = False
patCanMiss _ (PCons _ _ | PList _ | POr _ | PRng _ _ _ | PAnn _ _) = True

ctorHasSibling : OrdMap Bool -> String -> Bool
ctorHasSibling sib c = optionOr True (omLookup c sib)

-- constructor → whether its type declares another constructor, from a CProgram's
-- (ctor, type) table; the first row for a constructor name wins, as the emitter's
-- `ctorTypeOf` reads it.
siblingTable : List (String, String) -> OrdMap Bool
siblingTable t =
  let counts = typeCtorCounts t omEmpty
  siblingRows counts t omEmpty

typeCtorCounts : List (String, String) -> OrdMap Int -> OrdMap Int
typeCtorCounts [] acc = acc
typeCtorCounts ((_, ty) :: rest) acc =
  let n = match omLookup ty acc
    Some k => k + 1
    None => 1
  typeCtorCounts rest (omInsert ty n acc)

siblingRows : OrdMap Int -> List (String, String) -> OrdMap Bool -> OrdMap Bool
siblingRows _ [] acc = acc
siblingRows counts ((c, ty) :: rest) acc
  | omHasKey c acc = siblingRows counts rest acc
  | otherwise =
    let many = match omLookup ty counts
      Some k => k > 1
      None => True
    siblingRows counts rest (omInsert c many acc)

-- the let-refute site of a one-arm decision `letDecision` built, else None.
letDecisionSite : CTree -> Option Loc
letDecisionSite t = match treeFailSiteOpt t
  Some (LetRefuted l) => Some l
  _ => None

refoldProgram : (Pat -> Bool) -> CProgram -> CProgram
refoldProgram keep (CProgram groups ctorArs ctorTypes implEntries mctx facts) =
  CProgram
    (map (refoldBind keep) groups)
    ctorArs
    ctorTypes
    (map (refoldImpl keep) implEntries)
    mctx
    facts

refoldBind : (Pat -> Bool) -> CBind -> CBind
refoldBind keep (CBind n clauses site bid) =
  CBind n (map (refoldClause keep) clauses) site bid

refoldClause : (Pat -> Bool) -> CClause -> CClause
refoldClause keep (CClause pats body) = CClause pats (refoldExpr keep body)

refoldImpl : (Pat -> Bool) -> CImplEntry -> CImplEntry
refoldImpl keep (CImplEntry n s d (CImplTagged tag key iface sym ps pats body)) =
  CImplEntry
    n
    s
    d
    (CImplTagged tag key iface sym ps pats (refoldExpr keep body))
refoldImpl keep (CImplEntry n s d (CImplDefault ifaceId tag key sym ps pats body)) =
  CImplEntry
    n
    s
    d
    (CImplDefault ifaceId tag key sym ps pats (refoldExpr keep body))

refoldExpr : (Pat -> Bool) -> CExpr -> CExpr
refoldExpr keep (CDecision scrut [CArm pat [] body] tree)
  | isSomeLoc (letDecisionSite tree) && not (keep pat) =
    CLet False pat (refoldExpr keep scrut) (refoldExpr keep body)
refoldExpr keep (CDecision scrut arms tree) =
  CDecision (refoldExpr keep scrut) (map (refoldArm keep) arms) tree
refoldExpr _ (CLit l) = CLit l
refoldExpr _ (CVar x addr) = CVar x addr
refoldExpr keep (CApp f xs site) =
  CApp (refoldExpr keep f) (map (refoldExpr keep) xs) site
refoldExpr keep (CLam pats body) = CLam pats (refoldExpr keep body)
refoldExpr keep (CLet r pat e1 e2) =
  CLet r pat (refoldExpr keep e1) (refoldExpr keep e2)
refoldExpr keep (CLetGroup binds body) =
  CLetGroup (map (refoldBind keep) binds) (refoldExpr keep body)
refoldExpr keep (CMatch scrut arms) =
  CMatch (refoldExpr keep scrut) (map (refoldArm keep) arms)
refoldExpr keep (CIf c t e) =
  CIf (refoldExpr keep c) (refoldExpr keep t) (refoldExpr keep e)
refoldExpr keep (CBinPrim op l r tag site) =
  CBinPrim op (refoldExpr keep l) (refoldExpr keep r) tag site
refoldExpr keep (CUnOp op x tag loc) = CUnOp op (refoldExpr keep x) tag loc
refoldExpr keep (CTuple es) = CTuple (map (refoldExpr keep) es)
refoldExpr keep (CList es) = CList (map (refoldExpr keep) es)
refoldExpr keep (CRecord name fields) =
  CRecord name (map (refoldField keep) fields)
refoldExpr keep (CFieldAccess ex f n o) =
  CFieldAccess (refoldExpr keep ex) f n o
refoldExpr keep (CRecordUpdate name base fields) =
  CRecordUpdate name (refoldExpr keep base) (map (refoldField keep) fields)
refoldExpr keep (CVariantUpdate con base fields) =
  CVariantUpdate con (refoldExpr keep base) (map (refoldField keep) fields)
refoldExpr keep (CArray es) = CArray (map (refoldExpr keep) es)
refoldExpr keep (CRangeList lo hi incl) =
  CRangeList (refoldExpr keep lo) (refoldExpr keep hi) incl
refoldExpr keep (CRangeArray lo hi incl) =
  CRangeArray (refoldExpr keep lo) (refoldExpr keep hi) incl
refoldExpr keep (CBlock stmts) = CBlock (refoldStmts keep stmts)
refoldExpr _ (CMethod name (MethodEvidence iface arity r ir mr)) =
  CMethod name (MethodEvidence iface arity r ir mr)
refoldExpr _ (CDict name rs) = CDict name rs
refoldExpr keep (CStatic e) = CStatic (refoldExpr keep e)

-- A block that ends with a `lowerStmts` let decision gets its `let` statement
-- back, followed by the statements the decision took as its body.  A kept decision
-- that ended the block takes Unit as its body in place of the empty block.
refoldStmts : (Pat -> Bool) -> List CStmt -> List CStmt
refoldStmts _ [] = []
refoldStmts keep [CSExpr (CDecision scrut [CArm pat [] (CBlock rest)] tree)]
  | isSomeLoc (letDecisionSite tree) =
    let scrut2 = refoldExpr keep scrut
    if keep pat then
      let body =
        if isEmptyL rest then CLit LUnit else CBlock (refoldStmts keep rest)
      [CSExpr (CDecision scrut2 [CArm pat [] body] tree)]
    else
      CSLet False pat scrut2 :: refoldStmts keep rest
refoldStmts keep (s :: rest) = refoldStmt keep s :: refoldStmts keep rest

refoldStmt : (Pat -> Bool) -> CStmt -> CStmt
refoldStmt keep (CSExpr e) = CSExpr (refoldExpr keep e)
refoldStmt keep (CSLet r pat e) = CSLet r pat (refoldExpr keep e)
refoldStmt keep (CSAssign x e) = CSAssign x (refoldExpr keep e)

refoldArm : (Pat -> Bool) -> CArm -> CArm
refoldArm keep (CArm pat guards body) =
  CArm pat (map (refoldGuard keep) guards) (refoldExpr keep body)
refoldArm keep (CArmAlt pat guards owner) =
  CArmAlt pat (map (refoldGuard keep) guards) owner

refoldGuard : (Pat -> Bool) -> CGuard -> CGuard
refoldGuard keep (CGBool e) = CGBool (refoldExpr keep e)
refoldGuard keep (CGBind p e) = CGBind p (refoldExpr keep e)

refoldField : (Pat -> Bool) -> CField -> CField
refoldField keep (CField k o e) = CField k o (refoldExpr keep e)

isSomeLoc : Option Loc -> Bool
isSomeLoc (Some _) = True
isSomeLoc None = False

-- ── record-pattern → positional-constructor-pattern rewrite (native backend) ──
-- The LLVM emitter has no record-pattern path: records / named-field variants are
-- heap CELLS `[tag | field0 | field1 | …]` exactly like positional constructors,
-- so a `match` on one is destructured by the SAME cellTag-test + positional
-- field-extraction machinery `PCon` already drives (emitDecision / bindPattern).
-- A `PRec "T" recFields open` is therefore lowered to `PCon "T" [sub-pattern per
-- field IN DECLARED ORDER]`: each declared field of `T` contributes (a) the
-- matching `RecPatField`'s sub-pattern, (b) `PVar label` if it is a pun (`None`),
-- or (c) `PWild` if the field is unnamed in the pattern (covers both the open
-- `..` form and a fully-specified record naming a subset).  After the rewrite no
-- PRec reaches canonPat / bindPattern, so the emitter needs no record-specific code.
--
-- This is an EMIT-ONLY transform: the tree-walking core_ir_eval builds a record
-- of a constructor `ctorFieldOrdersRef` does not hold as a by-name `VRecord`, and
-- a positional `PCon` cannot match a `VRecord` value at all, so it must NOT see the
-- rewrite; its `PRec` arm matches both value shapes.  Hence it lives
-- in `lowerProgramEmitWith` — which the LLVM emit drivers call — NOT in the shared
-- `lowerProgramWithFacts` that core_ir_main / core_ir_eval use.  The field-order map is
-- DECLARED order (DData named-field variants), the same order
-- the emitters' record cell layout uses (each `CField` carries its ordinal), so
-- the positional indices line up with the cell's stored field offsets (verified by the fixture byte-diff).
-- It lowers an entire program, so it sets `wholeProgram`; a caller that lowers
-- one half of a split build passes its own config to `lowerProgramEmitChecked`.
export
lowerProgramEmitWith : ProgramFacts -> List Decl -> CProgram
lowerProgramEmitWith facts prog =
  lowerProgramEmitChecked wholeProgramConfig facts [] prog

-- The config `lowerProgramEmitWith` lowers under: `defaultPassConfig` with the
-- whole-program passes on.
export
wholeProgramConfig : PassConfig
wholeProgramConfig = { defaultPassConfig | wholeProgram = True }

-- The emitting lowering under [config] for a caller with no place to report a
-- finding.  [pins] are an already-compiled prelude object's (method, key,
-- symTag) impl rows (see `stampImplSymbols`); the caller sets `wholeProgram`
-- in [config] and a half of a split build leaves it False.  A fault panics
-- naming its pass, and requested dumps are dropped.
export
lowerProgramEmitChecked : PassConfig ->
  ProgramFacts ->
  List (String, String, String) ->
  List Decl ->
  CProgram
lowerProgramEmitChecked config facts pins prog =
  programOrPanic (lowerProgramEmitConfigured config facts pins prog)

-- The emitting lowering as a pass run: the faults and the dumps the config asked
-- for come back with the program.
export
lowerProgramEmitConfigured : PassConfig ->
  ProgramFacts ->
  List (String, String, String) ->
  List Decl ->
  PassRun
lowerProgramEmitConfigured config =
  lowerProgramEmitPasses emitPasses config noLinkedRows

-- The emitting lowering of a program that links the libraries [linked]
-- describes instead of lowering them: the program's declarations hold no
-- library function or impl body, and every reader of an arity, a dictionary
-- count or an instance reads [linked] beside the program's own rows
-- (`DeclFacts.factLinked`).  The program is never the whole program, so no
-- whole-program pass runs.  A fault panics naming its pass.
export
lowerProgramEmitLinked : LinkedRows ->
  PassConfig ->
  ProgramFacts ->
  List Decl ->
  CProgram
lowerProgramEmitLinked linked config facts prog =
  programOrPanic
    (lowerProgramEmitPasses
      emitPasses
      { config | wholeProgram = False }
      linked
      facts
      []
      prog)

-- Reporting uses the same selector at the same pipeline position; only the
-- invocation-local result sink differs. No report state enters the Core IR.
export
lowerProgramEmitReported : PassConfig ->
  ProgramFacts ->
  List (String, String, String) ->
  List Decl ->
  (PassRun, String)
lowerProgramEmitReported config facts pins prog =
  let report =
    Ref
      "[dictionary-specialization v1]\nskipped: untyped-lowering\n[/dictionary-specialization]"
  let specialize excluded p =
    let (out, text) = specializeWithReport defaultSpecializeBudget excluded p
    report := text
    out
  let run =
    lowerProgramEmitPasses
      (emitPassesWith specialize)
      config
      noLinkedRows
      facts
      pins
      prog
  (run, !report)

lowerProgramEmitPasses : List (CorePass PassCtx) ->
  PassConfig ->
  LinkedRows ->
  ProgramFacts ->
  List (String, String, String) ->
  List Decl ->
  PassRun
lowerProgramEmitPasses passes config linked facts pins prog =
  let sited = siteTrapCalls facts linked prog
  let lowered = lowerProgramWith facts facts.pfDispositions pins linked sited
  runPasses
    config
    (emitPassCtx config linked facts sited prog lowered)
    passes
    lowered

emitPassCtx : PassConfig ->
  LinkedRows ->
  ProgramFacts ->
  List Decl ->
  List Decl ->
  CProgram ->
  PassCtx
emitPassCtx config linked facts sited prog (CProgram _ _ _ entries _ _) = PassCtx {
  pcFacts = facts,
  pcDecls = prog,
  pcSited = sited,
  -- An emitting lowering is untyped exactly when no elaboration published the
  -- disposition table it lowered against (`lowerProgramWith`).
  pcLowering = match facts.pfDispositions
    Some _ => TypedLowering
    None => UntypedLowering,
  pcFieldOrders = declaredRecordFieldOrders prog,
  pcNoInline = noInlineFnNames prog ++ config.noInline,
  pcWholeProgram = config.wholeProgram,
  pcInterpreted = config.interpreted,
  pcJitted = config.jitted,
  pcClosedRoots = config.closedRoots,
  pcLinked = linked,
  pcEntries = entries,
}

-- The emitting lowering of one unit of a program emitted a unit at a time,
-- against the rows [linked] of the units before it.  The second program is the
-- unit as the optimising passes left it, before the passes that prepare it for
-- a backend: the bodies it exposes to the units after it
-- (`core_ir.exposeBodies`).  A fault panics naming its pass.
export
lowerUnit : LinkedRows ->
  PassConfig ->
  ProgramFacts ->
  List Decl ->
  (CProgram, CProgram)
lowerUnit linked config facts prog =
  let unitConfig = { config | wholeProgram = False }
  let sited = siteTrapCalls facts linked prog
  let lowered = lowerProgramWith facts facts.pfDispositions [] linked sited
  let ctx = emitPassCtx unitConfig linked facts sited prog lowered
  let (optimising, preparing) = passesUpTo "direct-sole-impl" emitPasses []
  let optimised = programOrPanic (runPasses unitConfig ctx optimising lowered)
  (programOrPanic (runPasses unitConfig ctx preparing optimised), optimised)

-- [passes] split before the pass named [name].
passesUpTo : String ->
  List (CorePass PassCtx) ->
  List (CorePass PassCtx) ->
  (List (CorePass PassCtx), List (CorePass PassCtx))
passesUpTo _ [] before = (reverseL before, [])
passesUpTo name (pass :: rest) before =
  if pass.passName == name then
    (reverseL before, pass :: rest)
  else
    passesUpTo name rest (pass :: before)

-- The declaration facts an emitting lowering publishes (see `DeclFacts`): every
-- instance's `requires` count, and the super count of each of their interfaces,
-- the linked library's instances among them (`withLinkedRows`).
-- Without a published table an interface has no supers, as the emitters lay a
-- dictionary out (`llvm_emit.superCountOf`).
emitDeclFacts : ProgramFacts ->
  List Decl ->
  Option CoreSymbolOrigins ->
  LinkedRows ->
  DeclFacts
emitDeclFacts facts decls symbols linked =
  let reqs = instanceReqCounts decls
  let table = optionOr emptyDispositionTable facts.pfDispositions
  -- A unit may load a slot of an interface no unit before it has an instance
  -- of, so it counts the supers of every interface declared.
  let declared =
    if isSome linked.linkedUnit then declaredIfaceWords decls else []
  let words =
    omKeys (omFromNames (map ifaceWordOfKey (omKeys reqs) ++ declared) omEmpty)
  withLinkedRows linked DeclFacts {
    factSymbolOrigins = symbols,
    factInitOrder = map (lowerInitOrders symbols) facts.pfInitOrders,
    factRequires = map (k => (k, optionOr 0 (omLookup k reqs))) (omKeys reqs),
    factSupers = map (w => (w, ifaceSuperCount w table)) words,
    factBinders = [],
    factMethodResults = methodResultFacts decls,
    factEntryOutcome = entryFact facts,
    factExterns = omEmpty,
    factManifests = facts.pfManifests,
    factLinked = noLinkedRows,
    factConstructors = None,
  }

-- The word of every interface [decls] declare.
declaredIfaceWords : List Decl -> List String
declaredIfaceWords decls = flatMap wordOf decls
  where
    wordOf (DAttrib _ d) = wordOf d
    wordOf (DInterface { name = ifaceName, ifaceOrigin = o, ... }) =
      [ifaceWordOf o ifaceName]
    wordOf _ = []

-- The carried initialisation order in Core names: each module's source names
-- through the Core functions' origins (`ModuleOrigin mid src`), keeping only the
-- names Core holds a bind for, since source DCE drops values before lowering.
-- A typechecked program always lowers with origins, so a carried order without
-- them is an internal error, never an empty order.
lowerInitOrders : Option CoreSymbolOrigins ->
  List (String, List String) ->
  List (String, List String)
lowerInitOrders None _ =
  panic "internal error: a carried initialisation order without symbol origins"
lowerInitOrders (Some symbols) orders =
  let functions = symbols.functions
  let byOrigin =
    fold
      (acc name => match omLookup name functions
        Some (origin@(ModuleOrigin _ _)) => omInsert (originKey origin) name acc
        _ => acc)
      omEmpty
      (omKeys functions)
  map
    ((mid, names) => (
      mid,
      filterMap
        (src => omLookup (originKey (ModuleOrigin mid src)) byOrigin)
        names,
    ))
    orders

entryFact : ProgramFacts -> Option EntryFact
entryFact facts =
  map
    (outcome => EntryFact {
      entryMainIsUnit = outcome.eoMainIsUnit,
      entryMainIsFloat = outcome.eoMainIsFloat,
    })
    facts.pfEntryOutcome

withDeclFacts : DeclFacts -> CProgram -> CProgram
withDeclFacts facts (CProgram groups ctorArs ctorTypes impls mctx _) =
  CProgram groups ctorArs ctorTypes impls mctx facts

cprogramSymbolOrigins : CProgram -> Option CoreSymbolOrigins
cprogramSymbolOrigins (CProgram _ _ _ _ _ facts) = facts.factSymbolOrigins

projectOrigins : SymbolOrigins ->
  List CBind ->
  List (String, String) ->
  List CImplEntry ->
  CoreSymbolOrigins
projectOrigins origins groups constructors impls = CoreSymbolOrigins {
  functions =
    fold
      (acc (CBind name _ _ bid) =>
        let origin = functionOrigin origins bid name
        match omLookup name acc
          Some old =>
            if old == origin then
              acc
            else
              panic "symbol origin: conflicting Core function"
          None => omInsert name origin acc)
      omEmpty
      groups,
  constructors =
    fold
      (acc (name, owner) =>
        let sourceRows =
          optionOrPanic
            "symbol origin: missing constructor owner"
            (omLookup owner origins.constructors)
        let origin =
          optionOrPanic
            "symbol origin: missing constructor"
            (omLookup name sourceRows)
        let rows = optionOr omEmpty (omLookup owner acc)
        match omLookup name rows
          Some old =>
            if old == origin then
              acc
            else
              panic "symbol origin: conflicting Core constructor"
          None => omInsert owner (omInsert name origin rows) acc)
      omEmpty
      constructors,
  impls =
    fold
      (acc entry =>
        let key = entryKey entry
        match omLookup key origins.impls
          Some mid => omInsert key mid acc
          None => acc)
      omEmpty
      impls,
}

-- ── binder stamps: every binder says what it holds ───────────────────────────
-- Run last, so no later pass can mint a binder it has not stamped.  A binder that
-- carries a source id is stamped from the binder table the lowering's facts carry
-- (`pfBinders`).  In a typed lowering a row the table lacks stays absent, which
-- `core_validate.validateBinderStamps` refuses; an untyped lowering has no table
-- to read, so its source binders are stamped `RTValue`, the answer "no static
-- fact", and a backend takes its generic path for them.  A binder with no id is
-- synthesized, by the typechecker or by an earlier lowering pass: it gets a fresh
-- id and a row of the type its right-hand side states, else `RTValue`.  A
-- synthesized function returns what its one clause's body states, else
-- `RTValue`.  The rows are snapshotted into the program's `DeclFacts`, so a
-- consumer never reads the typechecker's table, which the next elaboration
-- replaces.
stampBinders : Lowering -> Option BinderTypeTable -> CProgram -> CProgram
stampBinders lowering table prog =
  let rows = Ref BM.empty
  let stamped = mapProgramBinders (stampVisit lowering table rows) prog
  withBinderRows (BM.values !rows) stamped

-- [prog] with every binder stamped as an untyped lowering stamps it, for a driver
-- that builds Core by hand.
export
stampUntypedBindersWith : ProgramFacts -> CProgram -> CProgram
stampUntypedBindersWith facts prog =
  stampBinders UntypedLowering facts.pfBinders prog

-- Whether the program being lowered was elaborated, so that its source binders
-- have rows in the typechecker's table.
data Lowering = TypedLowering | UntypedLowering

stampVisit : Lowering ->
  Option BinderTypeTable ->
  Ref (BM.Map Int BinderRow) ->
  BinderSite ->
  String ->
  BinderId ->
  BinderId
stampVisit lowering table rows site x (bid@(BinderId _ n)) =
  if n >= 0 then
    match binderRowIn table bid
      Some row => rows := BM.insert n row !rows
      None => match lowering
        TypedLowering => ()
        UntypedLowering => rows := BM.insert n (untypedRow bid x site) !rows
    bid
  else
    let fresh = freshBinderId ""
    let ord = binderOrdinal fresh
    rows := BM.insert ord (mintedRow fresh x site) !rows
    fresh

mintedRow : BinderId -> String -> BinderSite -> BinderRow
mintedRow bid x (PatternBinder hint) = BinderRow {
  brId = bid,
  brName = x,
  brType = match hint
    Some rhs => optionOr RTValue (obviousRuntimeType rhs)
    None => RTValue,
  brReturns = None,
  brSigned = False,
}
mintedRow bid x (FunctionBinder clauses) =
  let ret = match clauses
    [CClause _ body] => optionOr RTValue (obviousRuntimeType body)
    _ => RTValue
  -- A function that takes parameters is itself a closure value.
  let self = if allList clauseHasParams clauses then RTValue else ret
  BinderRow {
    brId = bid,
    brName = x,
    brType = self,
    brReturns = Some ret,
    brSigned = False,
  }

-- A source binder of an untyped lowering: nothing is known of what it holds, nor
-- of what a function returns.
untypedRow : BinderId -> String -> BinderSite -> BinderRow
untypedRow bid x site = BinderRow {
  brId = bid,
  brName = x,
  brType = RTValue,
  brReturns = match site
    FunctionBinder _ => Some RTValue
    PatternBinder _ => None,
  brSigned = False,
}

cprogramCtorTypes : CProgram -> List (String, String)
cprogramCtorTypes (CProgram _ _ ctorTypes _ _ _) = ctorTypes

-- ── call modes: every application is read against its head's defined arity ────
-- A head's defined arity is the parameter count of the clause the lowering
-- emits for it: a binding's clause, the impl entry an `RKey` route selects, the
-- binding a `CDict` names (less the dictionaries the
-- occurrence supplies), a constructor's field count.  Each public lowering ends
-- with `finishPasses`: one eta pass, which may lengthen a clause, then
-- `stampCallModes`, which writes the mode into every application from the
-- clauses the eta pass produced.  `core_validate.validateCalls` reads the same
-- `definedArityOf`, so the stamp and the check cannot disagree about a table.

-- What a pass list reads besides the program: the facts, the declarations as
-- given and as the site-trap rewrite left them, the lowering mode, the
-- declared field order of each record, the top-level functions a
-- `@noinline` attribute marks, and the rows of the libraries the program links.
data PassCtx = PassCtx {
  pcFacts : ProgramFacts,
  pcDecls : List Decl,
  pcSited : List Decl,
  pcLowering : Lowering,
  pcFieldOrders : List (String, List String),
  pcNoInline : List String,
  pcWholeProgram : Bool,
  pcInterpreted : Bool,
  pcJitted : Bool,
  pcClosedRoots : Option (List String),
  pcLinked : LinkedRows,
  -- the impl entries of the program as lowered, before any pass
  pcEntries : List CImplEntry,
}

namedPass : String -> (PassCtx -> CProgram -> CProgram) -> CorePass PassCtx
namedPass passName f = CorePass { passName = passName, passRun = f }

-- A fault is an internal compiler error naming its pass.
programOrPanic : PassRun -> CProgram
programOrPanic run = match run.faults
  [] => run.program
  fault :: _ => panic "core pass \{fault.faultPass}: \{fault.faultMessage}"

-- The untyped and typed interpreter lowerings keep no refutable-let decision, so
-- both run this one list.
interpPasses : List (CorePass PassCtx)
interpPasses =
  namedPass "refold-lets" (_ p => refoldProgram noLetCheck p) :: finishPasses

-- The emitting lowering.  Order is the contract:
-- - the record-pattern rewrite precedes the refold, because `patCanMiss` reads the
--   record patterns it resolves;
-- - `finishPasses` end the list before the externs, which only add rows.
emitPasses : List (CorePass PassCtx)
emitPasses = emitPassesWith specializeDictionaries

emitPassesWith : (List String -> CProgram -> CProgram) ->
  List (CorePass PassCtx)
emitPassesWith specialize =
  [
      -- the facts are the program's from here on, so its constructor plan
      -- goes in with them
      namedPass
        "decl-facts"
        (c p =>
          withConstructorPlan
            (withDeclFacts
              (emitDeclFacts
                c.pcFacts
                c.pcSited
                (cprogramSymbolOrigins p)
                c.pcLinked)
              p)),
      -- after the declaration facts, which are the whole program's, and before
      -- every pass that rewrites a body
      namedPass "reach" (c p => closedReach c p),
      namedPass "record-patterns" (c p =>
        rewriteProgramRecPats c.pcFieldOrders p),
      namedPass
        "refold-lets"
        (_ p =>
          refoldProgram (patCanMiss (siblingTable (cprogramCtorTypes p))) p),
      -- before every pass that reads how many arguments a binding takes
      namedPass "take-lambda-params" (_ p => takeLambdaParams p),
      namedPass
        "saturate-extern-calls"
        (c p => saturateExternCalls c.pcFacts c.pcDecls p),
      -- optimization slot: passes here run before the stamps below, so eta, call
      -- modes, tail marks and binder stamps all see their output
      -- typed lowering only: the untyped lowering takes a value's representation
      -- from the declared signature of a call head (the binder rows
      -- `stampDeclaredSignatures` writes), so a rewrite that deletes a call head
      -- deletes that evidence.  The rewrite preserves meaning only when
      -- elaboration typed every node.
      namedPass "specialize-dictionaries" (c p =>
        typedOnly c.pcLowering (specialize c.pcNoInline) p),
      namedPass "rename-capturing-locals" (c p =>
        typedOnly c.pcLowering renameCapturingLocals p),
      namedPass "inline-trivial-calls" (c p =>
        typedOnly c.pcLowering (inlineTrivialCalls c.pcNoInline) p),
      namedPass "propagate-literal-globals" (c p =>
        typedOnly c.pcLowering (propagateLiteralGlobals c.pcNoInline) p),
      namedPass "inline-small-calls" (c p =>
        typedOnly
          c.pcLowering
          (inlineCallsFor (inlineReach c) c.pcNoInline c.pcFacts.pfBinders)
          p),
      namedPass
        "simplify"
        (c p => typedOnly c.pcLowering (simplifyProgram c.pcFacts.pfBinders) p),
      -- after the first round, which leaves a function written with an
      -- interface's methods as the constructor and lambda the split reads, and
      -- before the second, which takes the wrappers
      namedPass
        "split-wrapped-functions"
        (c p => nativeOnly c (splitWrappedFunctions c.pcNoInline) p),
      -- a loop called with a known function calls a copy made for it, which
      -- the second round then reduces; a jitted backend inlines such a call
      -- itself (`PassConfig.jitted`)
      namedPass
        "specialize-static-args"
        (c p => unlessJitted c (specializeStaticArgs c.pcNoInline) p),
      -- a second round reads each callee as the first round left it, so a call
      -- of a function whose own calls were inlined is judged by that body, as
      -- GHC's simplifier iterates over unfoldings it has already simplified
      -- A jitted backend runs one round: it makes no static-argument copies for
      -- the second to reduce, and V8 inlines the other calls it would take.
      namedPass "reinline-small-calls" (c p =>
        unlessJitted
          c
          (inlineCallsFor (inlineReach c) c.pcNoInline c.pcFacts.pfBinders)
          p),
      namedPass "resimplify" (c p =>
        unlessJitted c (simplifyProgram c.pcFacts.pfBinders) p),
      namedPass "rewrap-forwards" (c p => nativeOnly c rewrapForwards p),
      -- the passes above put an extern where a local that named it stood, and
      -- that local may have been applied to fewer arguments than it takes
      namedPass "resaturate-extern-calls" (c p =>
        saturateExternCalls c.pcFacts c.pcDecls p),
      namedPass "direct-sole-impl" (c p =>
        typedOnly
          c.pcLowering
          (wholeProgramOnly c.pcWholeProgram (directSoleImpl c.pcEntries))
          p),
      namedPass
        "lift-local-functions"
        (c p => typedOnly c.pcLowering liftLocalFunctions p),
      -- bytecode reads a trap's location from its call frames
      namedPass "site-generic-int" (c p =>
        if c.pcInterpreted then
          p
        else
          typedOnly c.pcLowering (siteGenericInt c.pcWholeProgram) p),
      namedPass "mark-static-data" (c p =>
        typedOnly c.pcLowering (q => markStaticData (planConstructors q) q) p),
    ]
    ++ finishPasses
    ++ [namedPass "lower-externs" (c p => lowerExterns c.pcFacts c.pcDecls p)]

-- Keep what a run of a closed program can use; a program with no closed roots is
-- left whole.
closedReach : PassCtx -> CProgram -> CProgram
closedReach c p = match c.pcClosedRoots
  Some roots => reachProgram roots p
  None => p

-- A pass whose result depends on the program being all of it.
wholeProgramOnly : Bool -> (CProgram -> CProgram) -> CProgram -> CProgram
wholeProgramOnly True f p = f p
wholeProgramOnly False _ p = p

typedOnly : Lowering -> (CProgram -> CProgram) -> CProgram -> CProgram
typedOnly TypedLowering f p = f p
typedOnly UntypedLowering _ p = p

-- `typedOnly`, for a pass a jitted backend does itself (`PassConfig.jitted`).
unlessJitted : PassCtx -> (CProgram -> CProgram) -> CProgram -> CProgram
unlessJitted c f p = if c.pcJitted then p else typedOnly c.pcLowering f p

-- A pass that makes or reads the workers of `core_opt_wrapper`.
nativeOnly : PassCtx -> (CProgram -> CProgram) -> CProgram -> CProgram
nativeOnly c f p = if wrapsFunctions c then typedOnly c.pcLowering f p else p

-- The lowering splits wrapped functions and inlines through them: a whole
-- program for the native backend, or a unit of one, whose workers have rows
-- like its other functions and whose wrappers are among the bodies it exposes.
-- A package is left as written: the VM follows a tail call of an export or of a
-- callback by the shape of the body it is in (`llvm_vm_bridge.tailsToExport`,
-- `callbackBody`), which a call inlined through a wrapper no longer has, and a
-- worker has no package row.
wrapsFunctions : PassCtx -> Bool
wrapsFunctions c =
  (c.pcWholeProgram || isSome c.pcLinked.linkedUnit)
    && not c.pcInterpreted
    && not c.pcJitted

-- The calls the inliner takes for the backend the program is lowered for.
inlineReach : PassCtx -> InlineReach
inlineReach c =
  if c.pcInterpreted then
    EverySmallCall
  else if wrapsFunctions c then
    ThroughWrappers
  else
    PayingCalls

-- The names of `emitPasses`, in order: what a dump request may name.
export
emitPassNames : List String
emitPassNames = map (p => p.passName) emitPasses

-- Call modes are stamped from the clauses the eta pass produced, so eta comes
-- first; tail marks and binder stamps read the stamped modes.
finishPasses : List (CorePass PassCtx)
finishPasses = [
  namedPass "eta-saturate" (_ p => etaSaturateProgram p),
  namedPass "call-modes" (_ p => stampCallModes p),
  namedPass "tail-sites" (_ p => markTailSites p),
  namedPass "binder-stamps" (c p =>
    stampBinders c.pcLowering c.pcFacts.pfBinders p),
]

-- A program's defined arities: each top-level binding's clause pattern count,
-- each constructor's field count, each impl entry's value arity by method and
-- route word (`entryArityKey`), and each method's least entry value arity.  A
-- linked library's rows (`DeclFacts.factLinked`) stand for its bindings and
-- entries; the program's own binding of a name wins.
public export data ArityEnv =
  ArityEnv (OrdMap Int) (OrdMap Int) (OrdMap Int) (OrdMap Int)

-- The local binders in scope: `Some k` for a let-group function whose clauses
-- take k parameters or a `let` of a k-parameter lambda, `None` for any other
-- binder.  A local shadows a top-level name of the same spelling.
export type CallScope = OrdMap (Option Int)

export
programArities : CProgram -> ArityEnv
programArities (CProgram groups ctors _ impls _ facts) =
  let tables = facts.factLinked.linkedTables
  ArityEnv
    (omFromPairs (map bindArityRow groups) tables.ltArities)
    (omFromPairs ctors omEmpty)
    (omFromPairs (map entryArityRow impls) tables.ltEntries)
    (leastEntryArities impls tables.ltLeast)

bindArityRow : CBind -> (String, Int)
bindArityRow (CBind name clauses _ _) = (name, clausesArity clauses)

clausesArity : List CClause -> Int
clausesArity ((CClause pats _) :: _) = listLen pats
clausesArity [] = 0

-- An entry's group key (`entryArityKey`) and value arity.
export
entryArityRow : CImplEntry -> (String, Int)
entryArityRow ent =
  (entryArityKey (implEntryMethodName ent) (entryKey ent), entryValueArity ent)

-- the parameters an entry or binding takes after its leading dictionaries
valueArity : List Pat -> Int
valueArity pats = listLen pats - leadingDictParams pats

leastEntryArities : List CImplEntry -> OrdMap Int -> OrdMap Int
leastEntryArities [] acc = acc
leastEntryArities (ent :: rest) acc =
  let (_, n) = entryArityRow ent
  let m = implEntryMethodName ent
  let least = match omLookup m acc
    Some k => min k n
    None => n
  leastEntryArities rest (omInsert m least acc)

implEntryMethodName : CImplEntry -> String
implEntryMethodName (CImplEntry m _ _ _) = m

-- The defined arity of an application head, or None when it has none statically:
-- a local closure, a lambda, an extern, a method reached through a runtime
-- dictionary or through no route, an application's result.
export
definedArityOf : ArityEnv -> CallScope -> CExpr -> Option Int
definedArityOf (env@(ArityEnv _ _ entries _)) scope expr = go expr
  where
    go (CVar x _) = match omLookup x scope
      Some local => local
      None => globalArityOf env x
    go (CMethod name (MethodEvidence _ _ (RKey key _ _) _ _)) =
      omLookup (entryArityKey name key) entries
    go (CDict name routes) = lessDicts (listLen routes) (go (CVar name AGlobal))
    go (CMethod _ _ | CLit _ | CApp _ _ _ | CLam _ _ | CLet _ _ _ _ | CLetGroup _ _ | CMatch _ _ | CDecision _ _ _ | CIf _ _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CBlock _ | CStatic _) =
      None

lessDicts : Int -> Option Int -> Option Int
lessDicts n (Some k) = Some (k - n)
lessDicts _ None = None

-- A top-level binding, then a constructor, then the `core__` binding a bare
-- prelude reference resolves to in both emitters.
globalArityOf : ArityEnv -> String -> Option Int
globalArityOf (env@(ArityEnv _ ctors _ _)) x =
  orElse
    (orElse (topArityOf env x) (omLookup x ctors))
    (topArityOf env (encodePair "core" x))

topArityOf : ArityEnv -> String -> Option Int
topArityOf (ArityEnv top _ _ _) x = omLookup x top

-- The mode of n arguments applied to a head of defined arity [arity].
export
callModeFor : Option Int -> Int -> CallMode
callModeFor None _ = CallDynamic
callModeFor (Some k) n =
  if n == k then
    CallExact
  else if n < k then
    CallPartial (k - n)
  else
    CallOver (n - k)

-- The scope after `let pat = rhs`: a variable bound to a lambda is a function
-- local of the lambda's parameter count, any other binder a non-function local.
export
bindLetScope : Pat -> CExpr -> CallScope -> CallScope
bindLetScope (PVar x _ _) (CLam (ps@(_ :: _)) _) s =
  omInsert x (Some (listLen ps)) s
bindLetScope pat _ s = bindPatScope pat s

-- The scope after a pattern: each variable it binds is a non-function local.
export
bindPatScope : Pat -> CallScope -> CallScope
bindPatScope pat s = fold (acc n => omInsert n None acc) s (patBinders pat)

export
bindPatsScope : List Pat -> CallScope -> CallScope
bindPatsScope [] s = s
bindPatsScope (p :: rest) s = bindPatsScope rest (bindPatScope p s)

-- A let group's functions, each at its clause pattern count.
export
bindGroupScope : List CBind -> CallScope -> CallScope
bindGroupScope [] s = s
bindGroupScope ((CBind name clauses _ _) :: rest) s =
  bindGroupScope rest (omInsert name (Some (clausesArity clauses)) s)

-- ── the eta pass ──────────────────────────────────────────────────────────────
-- What the pass reads of the program it is given.
data EtaEnv = EtaEnv { etaArities : ArityEnv, etaWork : OccurrenceWork }

-- A clause whose tail applies a method or a constrained function to fewer
-- arguments than that head is defined with takes the missing parameters itself,
-- and its tail applies them.  Only where nothing could tell the difference: every
-- argument of the tail is atomic, every `let` on the way to it binds an atomic
-- value, and every let-group binding on the way is a function, so delaying the
-- clause's work until its last parameter arrives runs nothing early or late.  A
-- clause with an effect before its result keeps its own arity.  The target is
-- the head's defined arity, read before the pass lengthens anything; through a
-- runtime dictionary it is the least arity of any entry of the method.  An impl
-- entry never grows past its method's declared arity.  Applies to top-level
-- bindings of one clause and to impl entries.  The entries of one method and
-- route word are the clauses of one define, so they are expanded together: when
-- the pass would leave them taking different arities, each entry of the group
-- whose body is a lambda literal first takes that lambda's parameters
-- (`mergeTailLambda`), and when even that leaves them different, none of them is
-- expanded.
etaSaturateProgram : CProgram -> CProgram
etaSaturateProgram (prog@(CProgram groups ctors ctorTypes impls mctx facts)) =
  let env = EtaEnv {
    etaArities = programArities prog,
    etaWork = occurrenceWork prog,
  }
  let expanded = map (ent => (ent, etaEntry env ent)) impls
  let split = splitEntryGroups (map snd expanded) omEmpty omEmpty
  let merged = map (pickMerged env split) expanded
  let stillSplit = splitEntryGroups (map snd merged) omEmpty omEmpty
  CProgram
    (map (etaBind env) groups)
    ctors
    ctorTypes
    (map (keepWholeGroup stillSplit) merged)
    mctx
    facts

-- A top-level value whose body is a lambda literal becomes the function of that
-- lambda's parameters, after the dictionaries it takes if it is constrained.  A
-- call of `f = x y => e` then names its define, as a call of `f x y = e` does, and
-- a self call in tail position is a jump.  Building the closure runs nothing, so
-- no one can tell the two apart, provided no parameter can miss: a missed lambda
-- parameter and a missed clause are reported at different places.  A function
-- that returns a lambda is left alone: applied to its own arguments it makes that
-- lambda's closure, which is cheaper to call than a partial application.  `main` is
-- the entry, never a function.
takeLambdaParams : CProgram -> CProgram
takeLambdaParams (prog@(CProgram groups ctors ctorTypes impls mctx facts)) =
  let canMiss = patCanMiss (siblingTable (cprogramCtorTypes prog))
  CProgram
    (map (takeBindLambda canMiss) groups)
    ctors
    ctorTypes
    impls
    mctx
    facts

takeBindLambda : (Pat -> Bool) -> CBind -> CBind
takeBindLambda canMiss (b@(CBind name [CClause pats (CLam (params@(_ :: _)) body)] site bid)) =
  if name /= "main"
    && leadingDictParams pats == listLen pats
    && not (anyList canMiss params) then
    CBind name [CClause (pats ++ params) body] site bid
  else
    b
takeBindLambda _ b = b

-- An entry of a split group, paired with its lambda-merged expansion.
pickMerged : EtaEnv ->
  OrdMap Unit ->
  (CImplEntry, CImplEntry) ->
  (CImplEntry, CImplEntry)
pickMerged env split (before, after) =
  if omHasKey (fst (entryArityRow before)) split then
    (before, etaEntry env (mergeEntryLambda before))
  else
    (before, after)

keepWholeGroup : OrdMap Unit -> (CImplEntry, CImplEntry) -> CImplEntry
keepWholeGroup split (before, after) =
  if omHasKey (fst (entryArityRow before)) split then before else after

mergeEntryLambda : CImplEntry -> CImplEntry
mergeEntryLambda (CImplEntry m s declared (CImplTagged tag key iface sym pos pats body)) =
  let (pats2, body2) = mergeTailLambda declared pats body
  CImplEntry m s declared (CImplTagged tag key iface sym pos pats2 body2)
mergeEntryLambda (CImplEntry m s declared (CImplDefault w tag key sym pos pats body)) =
  let (pats2, body2) = mergeTailLambda declared pats body
  CImplEntry m s declared (CImplDefault w tag key sym pos pats2 body2)

-- A clause whose body is a lambda literal takes the lambda's parameters as its
-- own, up to [declared] value parameters.  Building a closure runs nothing, so
-- no one can tell the two apart, provided each lambda parameter is a plain
-- variable (a refutable one would fall through to the next clause instead of
-- failing) that no clause parameter already binds.
mergeTailLambda : Int -> List Pat -> CExpr -> (List Pat, CExpr)
mergeTailLambda declared pats (body@(CLam (lamPats@(_ :: _)) inner)) =
  let bound = bindPatsScope pats omEmpty
  if valueArity pats + listLen lamPats <= declared
    && allList (isFreshVarPat bound) lamPats then
    -- Bound: one step per directly nested lambda literal, bounded by the declared arity.
    -- lint-disable-next-line rule-accumulator-append
    mergeTailLambda declared (pats ++ lamPats) inner
  else
    (pats, body)
mergeTailLambda _ pats body = (pats, body)

isFreshVarPat : CallScope -> Pat -> Bool
isFreshVarPat bound (PVar x _ _) = not (omHasKey x bound)
isFreshVarPat _ _ = False

-- The (method, route word) groups whose entries take more than one value arity,
-- keyed as `entryArityKey`.
splitEntryGroups : List CImplEntry -> OrdMap Int -> OrdMap Unit -> OrdMap Unit
splitEntryGroups [] _ split = split
splitEntryGroups (ent :: rest) seen split =
  let (key, n) = entryArityRow ent
  let split2 = match omLookup key seen
    Some k => if k == n then split else omInsert key () split
    None => split
  splitEntryGroups rest (omInsert key n seen) split2

etaBind : EtaEnv -> CBind -> CBind
etaBind env (b@(CBind name [CClause pats body] site bid)) =
  let missing = etaMissing env (bindPatsScope pats omEmpty) body
  if missing > 0 then CBind name [etaClause missing pats body] site bid else b
etaBind _ b = b

etaEntry : EtaEnv -> CImplEntry -> CImplEntry
etaEntry env (ent@(CImplEntry m s declared (CImplTagged tag key iface sym pos pats body))) =
  match etaEntryClause env declared pats body
    Some (CClause pats2 body2) =>
      CImplEntry m s declared (CImplTagged tag key iface sym pos pats2 body2)
    None => ent
etaEntry env (ent@(CImplEntry m s declared (CImplDefault w tag key sym pos pats body))) =
  match etaEntryClause env declared pats body
    Some (CClause pats2 body2) =>
      CImplEntry m s declared (CImplDefault w tag key sym pos pats2 body2)
    None => ent

etaEntryClause : EtaEnv -> Int -> List Pat -> CExpr -> Option CClause
etaEntryClause env declared pats body =
  let room = declared - valueArity pats
  let wanted = etaMissing env (bindPatsScope pats omEmpty) body
  let missing = min room wanted
  if missing > 0 then Some (etaClause missing pats body) else None

-- the parameters the clause's tail is short of, 0 when it may not be expanded
etaMissing : EtaEnv -> CallScope -> CExpr -> Int
etaMissing env scope (CLet _ pat rhs body) =
  if isAtomicArg env.etaWork scope rhs then
    etaMissing env (bindLetScope pat rhs scope) body
  else
    0
etaMissing env scope (CLetGroup binds body) =
  if allList isFunctionBind binds then
    etaMissing env (bindGroupScope binds scope) body
  else
    0
etaMissing env scope tailE =
  let (hd, args) = spineOf tailE
  if allList
    (isAtomicArg env.etaWork scope)
    args then match etaTargetArity env.etaArities scope hd
    Some k => k - listLen args
    None => 0
  else
    0

-- the defined arity of a method or constrained-function head; through a runtime
-- dictionary, the least over the method's entries
etaTargetArity : ArityEnv -> CallScope -> CExpr -> Option Int
etaTargetArity (ArityEnv _ _ _ least) _ (CMethod name (MethodEvidence _ _ route _ _))
  | isGivenRooted route = omLookup name least
etaTargetArity env scope (h@(CMethod _ _)) = definedArityOf env scope h
etaTargetArity env scope (h@(CDict _ _)) = definedArityOf env scope h
etaTargetArity _ _ _ = None

spineOf : CExpr -> (CExpr, List CExpr)
spineOf (CApp f args _) =
  let (hd, inner) = spineOf f
  (hd, inner ++ args)
spineOf e = (e, [])

isFunctionBind : CBind -> Bool
isFunctionBind (CBind _ clauses _ _) = allList clauseHasParams clauses

clauseHasParams : CClause -> Bool
clauseHasParams (CClause pats _) = isNonEmptyL pats

-- [missing] fresh parameters after [pats], applied at the body's tail
etaClause : Int -> List Pat -> CExpr -> CClause
etaClause missing pats body =
  let fresh = map etaParamName (range (listLen pats) (listLen pats + missing))
  CClause
    (pats ++ map (x => PVar x noDeclLoc noBinderId) fresh)
    (applyAtTail body (map (x => CVar x AGlobal) fresh))

etaParamName : Int -> String
etaParamName i = "$eta_" ++ intToString i

applyAtTail : CExpr -> List CExpr -> CExpr
applyAtTail (CLet r pat rhs body) args = CLet r pat rhs (applyAtTail body args)
applyAtTail (CLetGroup binds body) args =
  CLetGroup binds (applyAtTail body args)
applyAtTail body args = mkApp body args

-- ── the stamp ─────────────────────────────────────────────────────────────────
-- Writes every application's mode from the program's defined arities, merging a
-- head that is itself an application into its spine.  A `CVar` carries no
-- address that tells a parameter from a global, so the walk tracks the binders
-- in scope itself: a local named like a top-level function is not that function.
export
stampCallModes : CProgram -> CProgram
stampCallModes (prog@(CProgram groups ctors ctorTypes impls mctx facts)) =
  let env = programArities prog
  CProgram
    (map (callsBind env omEmpty) groups)
    ctors
    ctorTypes
    (map (callsEntry env) impls)
    mctx
    facts

callsBind : ArityEnv -> CallScope -> CBind -> CBind
callsBind env scope (CBind name clauses site bid) =
  CBind name (map (callsClause env scope) clauses) site bid

callsClause : ArityEnv -> CallScope -> CClause -> CClause
callsClause env scope (CClause pats body) =
  CClause pats (callsExpr env (bindPatsScope pats scope) body)

callsEntry : ArityEnv -> CImplEntry -> CImplEntry
callsEntry env (CImplEntry m s d (CImplTagged tag key iface sym pos pats body)) =
  CImplEntry
    m
    s
    d
    (CImplTagged
      tag
      key
      iface
      sym
      pos
      pats
      (callsExpr env (bindPatsScope pats omEmpty) body))
callsEntry env (CImplEntry m s d (CImplDefault w tag key sym pos pats body)) =
  CImplEntry
    m
    s
    d
    (CImplDefault
      w
      tag
      key
      sym
      pos
      pats
      (callsExpr env (bindPatsScope pats omEmpty) body))

-- Every constructor is listed, with no catch-all arm, so a new expression form
-- must decide where its binders scope.
callsExpr : ArityEnv -> CallScope -> CExpr -> CExpr
callsExpr env scope (CApp f args (CallSite _ tailPos loc)) =
  let args2 = map (callsExpr env scope) args
  match callsExpr env scope f
    CApp hd inner _ => callsApp env scope hd (inner ++ args2) tailPos loc
    hd => callsApp env scope hd args2 tailPos loc
callsExpr _ _ (CLit l) = CLit l
callsExpr _ _ (CVar x addr) = CVar x addr
callsExpr env scope (CLam pats body) =
  CLam pats (callsExpr env (bindPatsScope pats scope) body)
callsExpr env scope (CLet recF pat rhs body) =
  let inner = bindLetScope pat rhs scope
  CLet
    recF
    pat
    (callsExpr env (if recF then inner else scope) rhs)
    (callsExpr env inner body)
callsExpr env scope (CLetGroup binds body) =
  let inner = bindGroupScope binds scope
  CLetGroup (map (callsBind env inner) binds) (callsExpr env inner body)
callsExpr env scope (CMatch scrut arms) =
  CMatch (callsExpr env scope scrut) (map (callsArm env scope) arms)
callsExpr env scope (CDecision scrut arms tree) =
  CDecision (callsExpr env scope scrut) (map (callsArm env scope) arms) tree
callsExpr env scope (CIf c t e) =
  CIf (callsExpr env scope c) (callsExpr env scope t) (callsExpr env scope e)
callsExpr env scope (CBinPrim op l r tag site) =
  CBinPrim op (callsExpr env scope l) (callsExpr env scope r) tag site
callsExpr env scope (CUnOp op x t loc) = CUnOp op (callsExpr env scope x) t loc
callsExpr env scope (CTuple es) = CTuple (map (callsExpr env scope) es)
callsExpr env scope (CList es) = CList (map (callsExpr env scope) es)
callsExpr env scope (CRecord name fields) =
  CRecord name (map (callsField env scope) fields)
callsExpr env scope (CFieldAccess x label name ord) =
  CFieldAccess (callsExpr env scope x) label name ord
callsExpr env scope (CRecordUpdate name base fields) =
  CRecordUpdate
    name
    (callsExpr env scope base)
    (map (callsField env scope) fields)
callsExpr env scope (CVariantUpdate con base fields) =
  CVariantUpdate
    con
    (callsExpr env scope base)
    (map (callsField env scope) fields)
callsExpr env scope (CArray es) = CArray (map (callsExpr env scope) es)
callsExpr env scope (CRangeList lo hi incl) =
  CRangeList (callsExpr env scope lo) (callsExpr env scope hi) incl
callsExpr env scope (CRangeArray lo hi incl) =
  CRangeArray (callsExpr env scope lo) (callsExpr env scope hi) incl
callsExpr env scope (CBlock stmts) = CBlock (callsStmts env scope stmts)
callsExpr _ _ (CMethod name (MethodEvidence iface arity r ir mr)) =
  CMethod name (MethodEvidence iface arity r ir mr)
callsExpr _ _ (CDict name rs) = CDict name rs
callsExpr env scope (CStatic e) = CStatic (callsExpr env scope e)

callsApp : ArityEnv -> CallScope -> CExpr -> List CExpr -> Bool -> Loc -> CExpr
callsApp env scope hd args tailPos loc =
  CApp
    hd
    args
    (CallSite
      (callModeFor (definedArityOf env scope hd) (listLen args))
      tailPos
      loc)

-- An arm's pattern scopes over its guards and body; a `Pat <- e` guard's
-- pattern scopes over the guards after it and the body.
callsArm : ArityEnv -> CallScope -> CArm -> CArm
callsArm env scope (CArm pat guards body) =
  let inner = bindPatScope pat scope
  let (guards2, bodyScope) = callsGuards env inner guards
  CArm pat guards2 (callsExpr env bodyScope body)
callsArm env scope (CArmAlt pat guards owner) =
  let (guards2, _) = callsGuards env (bindPatScope pat scope) guards
  CArmAlt pat guards2 owner

callsGuards : ArityEnv -> CallScope -> List CGuard -> (List CGuard, CallScope)
callsGuards _ scope [] = ([], scope)
callsGuards env scope ((CGBool c) :: rest) =
  let (rest2, out) = callsGuards env scope rest
  (CGBool (callsExpr env scope c) :: rest2, out)
callsGuards env scope ((CGBind pat e) :: rest) =
  let (rest2, out) = callsGuards env (bindPatScope pat scope) rest
  (CGBind pat (callsExpr env scope e) :: rest2, out)

callsStmts : ArityEnv -> CallScope -> List CStmt -> List CStmt
callsStmts _ _ [] = []
callsStmts env scope ((CSExpr e) :: rest) =
  CSExpr (callsExpr env scope e) :: callsStmts env scope rest
callsStmts env scope ((CSLet recF pat e) :: rest) =
  let inner = bindLetScope pat e scope
  CSLet recF pat (callsExpr env (if recF then inner else scope) e)
    :: callsStmts env inner rest
callsStmts env scope ((CSAssign x e) :: rest) =
  CSAssign x (callsExpr env scope e) :: callsStmts env scope rest

callsField : ArityEnv -> CallScope -> CField -> CField
callsField env scope (CField k o e) = CField k o (callsExpr env scope e)

-- ── the tail flag ─────────────────────────────────────────────────────────────
-- Sets every application's tail flag from its position.  A clause with a
-- parameter and a lambda start a tail context; it passes through the branches
-- of an `if`, the arms of a match, the body of a `let` or let-group and the last
-- statement of a block.  A condition, scrutinee, guard, right-hand side,
-- argument, head or operand is never in tail position.  A partial application
-- allocates a closure and is never a call, so it is never flagged.  No catch-all
-- arm: a new expression form must decide whether it passes tail position on.
export
markTailSites : CProgram -> CProgram
markTailSites (CProgram groups ctors ctorTypes impls mctx facts) =
  CProgram
    (map tailBind groups)
    ctors
    ctorTypes
    (map tailEntry impls)
    mctx
    facts

tailBind : CBind -> CBind
tailBind (CBind name clauses site bid) =
  CBind name (map tailClause clauses) site bid

tailClause : CClause -> CClause
tailClause (CClause pats body) = CClause pats (tailExpr (isNonEmptyL pats) body)

tailEntry : CImplEntry -> CImplEntry
tailEntry (CImplEntry m s d (CImplTagged tag key iface sym pos pats body)) =
  CImplEntry
    m
    s
    d
    (CImplTagged tag key iface sym pos pats (tailExpr (isNonEmptyL pats) body))
tailEntry (CImplEntry m s d (CImplDefault w tag key sym pos pats body)) =
  CImplEntry
    m
    s
    d
    (CImplDefault w tag key sym pos pats (tailExpr (isNonEmptyL pats) body))

tailExpr : Bool -> CExpr -> CExpr
tailExpr tl (CApp f args (CallSite mode _ loc)) =
  CApp
    (tailExpr False f)
    (map (tailExpr False) args)
    (CallSite mode (tl && not (isPartialMode mode)) loc)
tailExpr _ (CLit l) = CLit l
tailExpr _ (CVar x addr) = CVar x addr
tailExpr _ (CLam pats body) = CLam pats (tailExpr True body)
tailExpr tl (CLet recF pat rhs body) =
  CLet recF pat (tailExpr False rhs) (tailExpr tl body)
tailExpr tl (CLetGroup binds body) =
  CLetGroup (map tailBind binds) (tailExpr tl body)
tailExpr tl (CMatch scrut arms) =
  CMatch (tailExpr False scrut) (map (tailArm tl) arms)
tailExpr tl (CDecision scrut arms tree) =
  CDecision (tailExpr False scrut) (map (tailArm tl) arms) tree
tailExpr tl (CIf c t e) = CIf (tailExpr False c) (tailExpr tl t) (tailExpr tl e)
tailExpr _ (CBinPrim op l r tag site) =
  CBinPrim op (tailExpr False l) (tailExpr False r) tag site
tailExpr _ (CUnOp op x tag loc) = CUnOp op (tailExpr False x) tag loc
tailExpr _ (CTuple es) = CTuple (map (tailExpr False) es)
tailExpr _ (CList es) = CList (map (tailExpr False) es)
tailExpr _ (CRecord name fields) = CRecord name (map tailField fields)
tailExpr _ (CFieldAccess x label name ord) =
  CFieldAccess (tailExpr False x) label name ord
tailExpr _ (CRecordUpdate name base fields) =
  CRecordUpdate name (tailExpr False base) (map tailField fields)
tailExpr _ (CVariantUpdate con base fields) =
  CVariantUpdate con (tailExpr False base) (map tailField fields)
tailExpr _ (CArray es) = CArray (map (tailExpr False) es)
tailExpr _ (CRangeList lo hi incl) =
  CRangeList (tailExpr False lo) (tailExpr False hi) incl
tailExpr _ (CRangeArray lo hi incl) =
  CRangeArray (tailExpr False lo) (tailExpr False hi) incl
tailExpr tl (CBlock stmts) = CBlock (tailStmts tl stmts)
tailExpr _ (CMethod name (MethodEvidence iface arity r ir mr)) =
  CMethod name (MethodEvidence iface arity r ir mr)
tailExpr _ (CDict name rs) = CDict name rs
tailExpr tl (CStatic e) = CStatic (tailExpr tl e)

-- A partial application builds a closure; it is never a call, so never a tail call.
export
isPartialMode : CallMode -> Bool
isPartialMode (CallPartial _) = True
isPartialMode CallExact = False
isPartialMode (CallOver _) = False
isPartialMode CallDynamic = False

tailArm : Bool -> CArm -> CArm
tailArm tl (CArm pat guards body) =
  CArm pat (map tailGuard guards) (tailExpr tl body)
tailArm _ (CArmAlt pat guards owner) = CArmAlt pat (map tailGuard guards) owner

tailGuard : CGuard -> CGuard
tailGuard (CGBool c) = CGBool (tailExpr False c)
tailGuard (CGBind pat e) = CGBind pat (tailExpr False e)

tailStmts : Bool -> List CStmt -> List CStmt
tailStmts _ [] = []
tailStmts tl [CSExpr e] = [CSExpr (tailExpr tl e)]
tailStmts tl (st :: rest) = tailStmt st :: tailStmts tl rest

tailStmt : CStmt -> CStmt
tailStmt (CSExpr e) = CSExpr (tailExpr False e)
tailStmt (CSLet recF pat e) = CSLet recF pat (tailExpr False e)
tailStmt (CSAssign x e) = CSAssign x (tailExpr False e)

tailField : CField -> CField
tailField (CField k o e) = CField k o (tailExpr False e)

-- ── located `panic` and `xs[i]` (native and wasm backends) ─────────────────────────────
-- A saturated `panic m` and an `xs[i]` that reads one of the prelude's own
-- `Index` impls trap inside a body that knows nothing of the caller, so the
-- caller's site travels in as an argument: `panic m` becomes `panicAt <site> m`
-- and `xs[i]` the impl's site-carrying twin, `arrayIndexAt <site> xs i`.  The
-- site is the start of the application, where `medaka run` reports it, as a
-- `siteSentinelName` literal the emitter packs.  Only a site with a file is
-- rewritten, so a build whose driver stamps no files lowers as before.  A twin
-- a linked library defines (a row of [linked]) counts as defined.
siteTrapCalls : ProgramFacts -> LinkedRows -> List Decl -> List Decl
siteTrapCalls facts linked prog =
  let linkedNames = linked.linkedTables.ltArities
  let twins =
    indexTwins
      (omFromNames
        (filter (n => omHasKey n linkedNames) indexTwinNames)
        (topFunNames prog omEmpty))
  map (siteTrapDecl facts twins) prog

-- The Core IR cannot tell the `panic` or `panicAt` extern from a local of the
-- same name, so a declaration that binds either anywhere keeps every `panic`
-- call as it was.
siteTrapDecl : ProgramFacts -> OrdMap String -> Decl -> Decl
siteTrapDecl facts twins d =
  let binders = declBinders d
  let panicFree = not (contains "panic" binders || contains "panicAt" binders)
  match mapProg (siteTrapExpr facts panicFree twins) [d]
    [d2] => d2
    _ => d

siteTrapExpr : ProgramFacts -> Bool -> OrdMap String -> Expr -> Expr
siteTrapExpr _ panicFree _twins (e@(EApp h m))
  | panicFree && isPanicHead h =
    sitedCall (exprStartLoc e) (EVar "panicAt") [m] e
siteTrapExpr facts _ twins (e@(EApp (EApp h a) i)) =
  match indexTwinOf facts twins h
    Some twin => sitedCall (exprStartLoc e) (EVar twin) [a, i] e
    None => e
siteTrapExpr _ _ _ e = e

-- `f <site> args…`, or [orig] when [site] names no file. The second clause is
-- `noDeclLoc`'s span after the driver stamped a file onto it: still no site.
sitedCall : Loc -> Expr -> List Expr -> Expr -> Expr
sitedCall (Loc "" _ _ _ _) _ _ orig = orig
sitedCall (Loc _ 1 0 1 0) _ _ orig = orig
sitedCall loc fn args _ = applyAll (EApp fn (siteLiteral loc)) args

applyAll : Expr -> List Expr -> Expr
applyAll f [] = f
applyAll f (x :: rest) = applyAll (EApp f x) rest

siteLiteral : Loc -> Expr
siteLiteral (Loc f line col endLine endCol) = applyAll (EVar siteSentinelName) [
  ELit (LString f),
  ELit (LInt line),
  ELit (LInt col),
  ELit (LInt endLine),
  ELit (LInt endCol),
]

isPanicHead : Expr -> Bool
isPanicHead (ELoc _ e) = isPanicHead e
isPanicHead (EVar "panic") = True
isPanicHead (ERef "panic" _) = True
isPanicHead (EVarAt "panic" AGlobal) = True
isPanicHead _ = False

-- The prelude's `Index` impls, by route key, and the twin each one's body is.
-- A twin the program does not define (a driver that lowers no prelude) is left
-- out, so its `xs[i]` keeps the plain method call.
indexTwins : OrdMap Unit -> OrdMap String
indexTwins names = indexTwinsGo names indexTwinTable omEmpty

indexTwinTable : List (String, String)
indexTwinTable = [
  ("core::Index|(Array a) Int a|", "arrayIndexAt"),
  ("core::Index|(List a) Int a|", "listIndexAt"),
  ("core::Index|String Int Char|", "stringIndexAt"),
]

-- The twins' emitted names in a program whose prelude is mangled. A lowering
-- that hands the twin's `$site` argument to a native callee keeps them out of
-- the inliner, so the sentinel stays a direct argument of the twin.
export
indexTwinNames : List String
indexTwinNames = map (t => encodePair "core" (snd t)) indexTwinTable

indexTwinsGo : OrdMap Unit ->
  List (String, String) ->
  OrdMap String ->
  OrdMap String
indexTwinsGo _ [] acc = acc
indexTwinsGo names ((key, twin) :: rest) acc = match preludeFunName names twin
  Some n => indexTwinsGo names rest (omInsert key n acc)
  None => indexTwinsGo names rest acc

-- [n]'s emitted name: mangled as a prelude function, or bare when unmangled.
preludeFunName : OrdMap Unit -> String -> Option String
preludeFunName names n
  | omHasKey (encodePair "core" n) names = Some (encodePair "core" n)
  | omHasKey n names = Some n
  | otherwise = None

topFunNames : List Decl -> OrdMap Unit -> OrdMap Unit
topFunNames [] acc = acc
topFunNames ((DFunDef _ n _ _ _ _) :: rest) acc =
  topFunNames rest (omInsert n () acc)
topFunNames ((DAttrib _ d) :: rest) acc = topFunNames (d :: rest) acc
topFunNames (_ :: rest) acc = topFunNames rest acc

-- The top-level functions a `@noinline` attribute marks, by bind name.  The
-- attribute wraps the signature above a definition, or a definition written
-- without one; stacked attributes nest, so the walk looks through each layer.
export
noInlineFnNames : List Decl -> List String
noInlineFnNames [] = []
noInlineFnNames ((DAttrib attrs d) :: rest) =
  if hasNoInline attrs then
    attribTargetName d ++ noInlineFnNames rest
  else
    noInlineFnNames (d :: rest)
noInlineFnNames (_ :: rest) = noInlineFnNames rest

hasNoInline : List Attr -> Bool
hasNoInline [] = False
hasNoInline (AttrNoInline :: _) = True
hasNoInline (_ :: rest) = hasNoInline rest

attribTargetName : Decl -> List String
attribTargetName (DAttrib _ d) = attribTargetName d
attribTargetName (DTypeSig _ n _ _) = [n]
attribTargetName (DFunDef _ n _ _ _ _) = [n]
attribTargetName _ = []

indexTwinOf : ProgramFacts -> OrdMap String -> Expr -> Option String
indexTwinOf facts twins x0 = go x0
  where
    go (ELoc _ h) = go h
    go (EMethodAt "index" _ ev) =
      let evidence = facts.pfEvidence
      match evMethodRoutesIn evidence ev
        (_, _, RKey key _ _, _, _) => omLookup key twins
        _ => None
    go _ = None

-- Every name a pattern or a local function binds in [d], its own parameters
-- and its methods' included.
declBinders : Decl -> List String
declBinders (DImpl { methods, ... }) = flatMap implMethodBinders methods
declBinders (DInterface { methods, ... }) = flatMap ifaceMethodBinders methods
declBinders (DAttrib _ d) = declBinders d
declBinders d = localBoundNames [d] ++ localFunNames d

implMethodBinders : ImplMethod -> List String
implMethodBinders (ImplMethod n ps body) =
  declBinders (DFunDef False n ps body noDeclLoc noBinderId)

ifaceMethodBinders : IfaceMethod -> List String
ifaceMethodBinders (IfaceMethod n _ (Some (MethodDefault clauses)) _) =
  flatMap
    (c => match c
      FunClause ps body => implMethodBinders (ImplMethod n ps body))
    clauses
ifaceMethodBinders _ = []

-- the names of the `let`/`where` functions [d] defines (`localBoundNames`
-- counts their parameters but not the names themselves).
localFunNames : Decl -> List String
localFunNames d =
  let acc = Ref []
  let _ = mapProg (noteLocalFuns acc) [d]
  !acc

noteLocalFuns : Ref (List String) -> Expr -> Expr
noteLocalFuns acc (e@(ELetGroup binds _)) =
  acc := map letBindName binds ++ !acc
  e
noteLocalFuns _ e = e

-- the single pattern rewrite: a record pattern becomes a positional constructor
-- pattern over the type's declared field order; recurse into EVERY nested form.
rewritePat : RecOrders -> Pat -> Pat
rewritePat fo (PRec name org recFields _) = match recLabelsOf fo name
  Some labels => PCon name org (map (recPatForLabel fo recFields) labels)
  None => PRec name org (map (rewriteRecPatField fo) recFields) False
-- no declared order found (e.g. an anonymous record with no `data`): leave the
-- PRec untouched — the emitter's existing gap-path reports it, no silent miscompile.

rewritePat fo (PCon c org args) = PCon c org (map (rewritePat fo) args)
rewritePat fo (PCons h t) = PCons (rewritePat fo h) (rewritePat fo t)
rewritePat fo (PTuple ps) = PTuple (map (rewritePat fo) ps)
rewritePat fo (PList ps) = PList (map (rewritePat fo) ps)
rewritePat fo (PAs x l bid p) = PAs x l bid (rewritePat fo p)
rewritePat _ (p@(PVar _ _ _ | PWild | PLit _ | POr _ | PRng _ _ _ | PAnn _ _)) =
  p

-- the sub-pattern bound to declared field `label`: the named field's sub-pattern
-- (recursively rewritten), `PVar label` for a pun, or `PWild` when the field is
-- not named in the pattern (open `..` / subset).
recPatForLabel : RecOrders -> List RecPatField -> String -> Pat
recPatForLabel fo recFields label = match findRecField label recFields
  Some (RecPatField _ fl _ (Some sub)) => rewritePat fo sub
  Some (RecPatField _ fl bid None) => PVar label fl bid
  None => PWild

findRecField : String -> List RecPatField -> Option RecPatField
findRecField _ [] = None
findRecField label ((RecPatField l fl bid sub) :: rest)
  | l == label = Some (RecPatField l fl bid sub)
  | otherwise = findRecField label rest

rewriteRecPatField : RecOrders -> RecPatField -> RecPatField
rewriteRecPatField fo (RecPatField l fl bid (Some sub)) =
  RecPatField l fl bid (Some (rewritePat fo sub))
rewriteRecPatField _ (RecPatField l fl bid None) = RecPatField l fl bid None

-- ── apply the rewrite to every pattern position the lowered Core IR carries ───
-- Walks the whole program (groups + impls), rewriting every pattern and — for a
-- CDecision — RECOMPILING its decision tree from the rewritten arms (the tree was
-- built from the original PRec arms, which canonPat wildcarded; the rewritten PCon
-- arms compile to a proper constructor switch with no needs-guard fall-through).
rewriteProgramRecPats : List (String, List String) -> CProgram -> CProgram
rewriteProgramRecPats fo0 (CProgram groups ctorArs ctorTypes implEntries mctx facts) =
  let fo = recOrdersOf fo0
  CProgram
    (map (rewriteBindRP fo) groups)
    ctorArs
    ctorTypes
    (map (rewriteImplRP fo) implEntries)
    mctx
    facts

rewriteBindRP : RecOrders -> CBind -> CBind
rewriteBindRP fo (CBind n clauses site bid) =
  CBind n (map (rewriteClauseRP fo) clauses) site bid

rewriteClauseRP : RecOrders -> CClause -> CClause
rewriteClauseRP fo (CClause pats body) =
  CClause (map (rewritePat fo) pats) (rewriteExprRP fo body)

rewriteImplRP : RecOrders -> CImplEntry -> CImplEntry
rewriteImplRP fo (CImplEntry n s d (CImplTagged tag key iface sym ps pats body)) =
  CImplEntry
    n
    s
    d
    (CImplTagged
      tag
      key
      iface
      sym
      ps
      (map (rewritePat fo) pats)
      (rewriteExprRP fo body))
rewriteImplRP fo (CImplEntry n s d (CImplDefault ifaceId tag key sym ps pats body)) =
  CImplEntry
    n
    s
    d
    (CImplDefault
      ifaceId
      tag
      key
      sym
      ps
      (map (rewritePat fo) pats)
      (rewriteExprRP fo body))

rewriteExprRP : RecOrders -> CExpr -> CExpr
rewriteExprRP _ (CLit l) = CLit l
rewriteExprRP _ (CVar x addr) = CVar x addr
rewriteExprRP fo (CApp f xs site) =
  CApp (rewriteExprRP fo f) (map (rewriteExprRP fo) xs) site
rewriteExprRP fo (CLam pats body) =
  CLam (map (rewritePat fo) pats) (rewriteExprRP fo body)
rewriteExprRP fo (CLet r pat e1 e2) =
  CLet r (rewritePat fo pat) (rewriteExprRP fo e1) (rewriteExprRP fo e2)
rewriteExprRP fo (CLetGroup binds body) =
  CLetGroup (map (rewriteBindRP fo) binds) (rewriteExprRP fo body)
rewriteExprRP fo (CMatch scrut arms) =
  CMatch (rewriteExprRP fo scrut) (map (rewriteArmRP fo) arms)
rewriteExprRP fo (CDecision scrut arms tree) =
  let arms2 = map (rewriteArmRP fo) arms
  CDecision
    (rewriteExprRP fo scrut)
    arms2
    (compileArmsC (treeFailSite tree) arms2)
rewriteExprRP fo (CIf c t e) =
  CIf (rewriteExprRP fo c) (rewriteExprRP fo t) (rewriteExprRP fo e)
rewriteExprRP fo (CBinPrim op l r tag site) =
  CBinPrim op (rewriteExprRP fo l) (rewriteExprRP fo r) tag site
rewriteExprRP fo (CUnOp op x tag loc) = CUnOp op (rewriteExprRP fo x) tag loc
rewriteExprRP fo (CTuple es) = CTuple (map (rewriteExprRP fo) es)
rewriteExprRP fo (CList es) = CList (map (rewriteExprRP fo) es)
rewriteExprRP fo (CRecord name fields) =
  normalizeRecordOrder fo name (map (rewriteFieldRP fo) fields)
rewriteExprRP fo (CFieldAccess ex f n _) =
  stampFieldAccess fo (rewriteExprRP fo ex) f n
rewriteExprRP fo (CRecordUpdate name base fields) =
  normalizeRecordUpdate
    fo
    name
    (rewriteExprRP fo base)
    (map (rewriteFieldRP fo) fields)
rewriteExprRP fo (CVariantUpdate con base fields) =
  normalizeVariantUpdate
    fo
    con
    (rewriteExprRP fo base)
    (map (rewriteFieldRP fo) fields)
rewriteExprRP fo (CArray es) = CArray (map (rewriteExprRP fo) es)
rewriteExprRP fo (CRangeList lo hi incl) =
  CRangeList (rewriteExprRP fo lo) (rewriteExprRP fo hi) incl
rewriteExprRP fo (CRangeArray lo hi incl) =
  CRangeArray (rewriteExprRP fo lo) (rewriteExprRP fo hi) incl
rewriteExprRP fo (CBlock stmts) = CBlock (map (rewriteStmtRP fo) stmts)
rewriteExprRP _ (CMethod name (MethodEvidence iface arity r ir mr)) =
  CMethod name (MethodEvidence iface arity r ir mr)
rewriteExprRP _ (CDict name rs) = CDict name rs
rewriteExprRP fo (CStatic e) = CStatic (rewriteExprRP fo e)

rewriteArmRP : RecOrders -> CArm -> CArm
rewriteArmRP fo (CArm pat guards body) =
  CArm
    (rewritePat fo pat)
    (map (rewriteGuardRP fo) guards)
    (rewriteExprRP fo body)
rewriteArmRP fo (CArmAlt pat guards owner) =
  CArmAlt (rewritePat fo pat) (map (rewriteGuardRP fo) guards) owner

rewriteGuardRP : RecOrders -> CGuard -> CGuard
rewriteGuardRP fo (CGBool e) = CGBool (rewriteExprRP fo e)
rewriteGuardRP fo (CGBind p e) = CGBind (rewritePat fo p) (rewriteExprRP fo e)

rewriteStmtRP : RecOrders -> CStmt -> CStmt
rewriteStmtRP fo (CSExpr e) = CSExpr (rewriteExprRP fo e)
rewriteStmtRP fo (CSLet r pat e) =
  CSLet r (rewritePat fo pat) (rewriteExprRP fo e)
rewriteStmtRP fo (CSAssign x e) = CSAssign x (rewriteExprRP fo e)

rewriteFieldRP : RecOrders -> CField -> CField
rewriteFieldRP fo (CField k o e) = CField k o (rewriteExprRP fo e)

-- ── #1513, #1518: every record node carries each field's declared ordinal ────
-- A record cell is stored POSITIONALLY in the DECLARED field order, and every
-- reader (field access, update, variant update, the `PRec`->`PCon` rewrite above)
-- indexes by it.  This pass is where that order is decided, once: it stamps the
-- ordinal on every `CField` of `CRecord`/`CRecordUpdate`/`CVariantUpdate` and on
-- every `CFieldAccess`, and resolves the record a node belongs to.  Both emitters
-- read the ordinal and keep no field-order table of their own.  An ordinal of -1
-- is an unstamped node (`core_validate` refuses it).
--
-- Field expressions are never reordered as NODES: a literal or update written out
-- of declared order binds each expression to a temporary in written order first and
-- the record node then refers to the temporaries in declared order, so a field
-- expression with an effect still runs when the source says (language-design.md,
-- written order, exactly once).  A node already in declared order is rebuilt
-- byte-identically apart from the ordinals.  A node whose labels cannot be matched
-- against the declaration is left unstamped rather than guessed at.

-- (record name -> declared labels) first entry wins; (label -> owning record and
-- its labels) is the FIRST record in declaration order that owns the label.
data RecOrders = RecOrders (OrdMap (List String)) (OrdMap (String, List String))

recOrdersOf : List (String, List String) -> RecOrders
recOrdersOf fo =
  let rev = reverseL fo
  RecOrders (omFromPairs rev omEmpty) (recLabelOwners rev omEmpty)

recLabelOwners : List (String, List String) ->
  OrdMap (String, List String) ->
  OrdMap (String, List String)
recLabelOwners [] acc = acc
recLabelOwners ((name, labels) :: rest) acc =
  recLabelOwners rest (insertOwner (name, labels) labels acc)

insertOwner : (String, List String) ->
  List String ->
  OrdMap (String, List String) ->
  OrdMap (String, List String)
insertOwner _ [] acc = acc
insertOwner owner (l :: rest) acc =
  insertOwner owner rest (omInsert l owner acc)

recLabelsOf : RecOrders -> String -> Option (List String)
recLabelsOf (RecOrders byName _) name = omLookup name byName

recOwnerOfLabel : RecOrders -> String -> Option (String, List String)
recOwnerOfLabel (RecOrders _ byLabel) label = omLookup label byLabel

-- the record a node names when that record is declared and owns `label`; else the
-- first record that owns `label`.
resolveRecord : RecOrders -> String -> String -> Option (String, List String)
resolveRecord fo name label = match recLabelsOf fo name
  Some labels =>
    if contains label labels then
      Some (name, labels)
    else
      recOwnerOfLabel fo label
  None => recOwnerOfLabel fo label

labelOrdinal : String -> List String -> Int
labelOrdinal label labels = labelOrdinalFrom 0 label labels

labelOrdinalFrom : Int -> String -> List String -> Int
labelOrdinalFrom _ _ [] = -1
labelOrdinalFrom i label (l :: rest) =
  if l == label then i else labelOrdinalFrom (i + 1) label rest

-- `.value` is a record's field only where the typechecker stamped the read with
-- a record that declares `value`.  Everywhere else it is the `Ref` read, which
-- stays unstamped: no other record that declares `value` is looked for.
stampFieldAccess : RecOrders -> CExpr -> String -> String -> CExpr
stampFieldAccess fo ex "value" n = match recLabelsOf fo n
  Some labels if contains "value" labels =>
    CFieldAccess ex "value" n (labelOrdinal "value" labels)
  _ => CFieldAccess ex "value" "" (-1)
stampFieldAccess fo ex f n = match resolveRecord fo n f
  Some (name, labels) => CFieldAccess ex f name (labelOrdinal f labels)
  None => CFieldAccess ex f n (-1)

normalizeRecordOrder : RecOrders -> String -> List CField -> CExpr
normalizeRecordOrder fo name fields = match recLabelsOf fo name
  None => CRecord name fields
  Some labels =>
    let written = map cFieldLabel fields
    if not (isPermutationOf written labels) then
      CRecord name fields
    else if written == labels then
      CRecord name (map (stampField labels) fields)
    else
      bindFieldTemps fields (CRecord name (map (recTempField labels) labels))

-- An update: the record is resolved like a field access (by the first written
-- label); `base` is bound first, then the overrides in written order, when the
-- written order is not the declared order.
normalizeRecordUpdate : RecOrders -> String -> CExpr -> List CField -> CExpr
normalizeRecordUpdate _ name base [] = CRecordUpdate name base []
normalizeRecordUpdate fo name base (fields@((CField k0 _ _) :: _)) =
  match resolveRecord fo name k0
    None => CRecordUpdate name base fields
    Some (rname, labels) => stampUpdate (CRecordUpdate rname) labels base fields

normalizeVariantUpdate : RecOrders -> String -> CExpr -> List CField -> CExpr
normalizeVariantUpdate fo con base fields = match recLabelsOf fo con
  None => CVariantUpdate con base fields
  Some labels => stampUpdate (CVariantUpdate con) labels base fields

stampUpdate : (CExpr -> List CField -> CExpr) ->
  List String ->
  CExpr ->
  List CField ->
  CExpr
stampUpdate mk labels base fields =
  let stamped = map (stampField labels) fields
  if anyList (f => cFieldOrdinal f < 0) stamped then
    mk base fields
  else if isSortedBy (a b => cFieldOrdinal a < cFieldOrdinal b) stamped then
    mk base stamped
  else
    bindUpdateTemps
      stamped
      (mk
        (CVar updateBaseTemp AGlobal)
        (map recTempFieldOf (sortByOrdinal stamped)))
      base

sortByOrdinal : List CField -> List CField
sortByOrdinal fs =
  sortBy (a b => compare (cFieldOrdinal a) (cFieldOrdinal b)) fs

-- every declared label appears exactly once among the written ones, and vice versa.
-- Lengths equal + every declared label written => a permutation, because the
-- typechecker already rejects a literal that names the same field twice
-- (T-REPEATED-FIELD) or one the record does not declare (T-UNKNOWN-FIELD).
isPermutationOf : List String -> List String -> Bool
isPermutationOf written labels =
  listLen written == listLen labels && allList (l => contains l written) labels

cFieldLabel : CField -> String
cFieldLabel (CField k _ _) = k

cFieldOrdinal : CField -> Int
cFieldOrdinal (CField _ o _) = o

stampField : List String -> CField -> CField
stampField labels (CField k _ e) = CField k (labelOrdinal k labels) e

-- `$rf$<label>` cannot collide with a user binder (`$` is not an identifier
-- character) and is unique within one node because its labels are.  A nested
-- node's temporaries shadow only inside the field expression that contains it,
-- which is closed before the outer node reads its own temporaries back.
recTempName : String -> String
recTempName label = "$rf$" ++ label

updateBaseTemp : String
updateBaseTemp = "$rf$base"

recTempField : List String -> String -> CField
recTempField labels label =
  CField label (labelOrdinal label labels) (CVar (recTempName label) AGlobal)

recTempFieldOf : CField -> CField
recTempFieldOf (CField k o _) = CField k o (CVar (recTempName k) AGlobal)

bindFieldTemps : List CField -> CExpr -> CExpr
bindFieldTemps [] body = body
bindFieldTemps ((CField k _ ex) :: rest) body =
  CLet
    False
    (PVar (recTempName k) (Loc "" 0 0 0 0) noBinderId)
    ex
    (bindFieldTemps rest body)

bindUpdateTemps : List CField -> CExpr -> CExpr -> CExpr
bindUpdateTemps fields body base =
  CLet
    False
    (PVar updateBaseTemp (Loc "" 0 0 0 0) noBinderId)
    base
    (bindFieldTemps fields body)

-- recompile a CDecision's tree from rewritten arms (same call lowerMatch makes).
compileArmsC : FailSite -> List CArm -> CTree
compileArmsC site arms =
  compileTree site (map carmHasGuard arms) (cInitialRows arms 0)

carmHasGuard : CArm -> Bool
carmHasGuard (CArm pat gs _) = isNonEmptyL gs || patNeedsGuard pat
carmHasGuard (CArmAlt pat gs _) = isNonEmptyL gs || patNeedsGuard pat

cInitialRows : List CArm -> Int -> List (List Pat, Int)
cInitialRows [] _ = []
cInitialRows (arm :: rest) i =
  ([canonPat (carmPat arm)], i) :: cInitialRows rest (i + 1)

carmPat : CArm -> Pat
carmPat (CArm pat _ _) = pat
carmPat (CArmAlt pat _ _) = pat

-- the top-level function-group half of lowerProgramWithFacts, exposed for the
-- multi-module driver (core_ir_eval.cevalModules), which lowers each module's
-- groups separately (per-module local frames) rather than as one flat program.
export
lowerGroupsWith : ProgramFacts -> List Decl -> List CBind
lowerGroupsWith facts prog =
  map (refoldBind noLetCheck) (lowerGroupsRaw facts prog)

lowerGroupsRaw : ProgramFacts -> List Decl -> List CBind
lowerGroupsRaw facts prog =
  map snd (groupOriginClauses (funClausesOf facts (originsFor facts prog) prog))

originsFor : ProgramFacts -> List Decl -> SymbolOrigins
originsFor facts prog = match facts.pfSymbolOrigins
  Some origins => origins
  None => singleProgramOrigins prog

export data OriginClause = OriginClause SymbolOrigin String CClause Loc BinderId

groupOriginClauses : List OriginClause -> List (SymbolOrigin, CBind)
groupOriginClauses clauses =
  map
    groupToBind
    (groupSortIndex (groupRuns (groupSortKey (groupTag clauses 0))))

groupTag : List OriginClause -> Int -> List ((String, Int), OriginClause)
groupTag [] _ = []
groupTag ((row@(OriginClause origin _ _ _ _)) :: rest) i =
  ((originKey origin, i), row) :: groupTag rest (i + 1)

lgSplit : List a -> (List a, List a)
lgSplit [] = ([], [])
lgSplit [x] = ([x], [])
lgSplit (x :: y :: rest) =
  let (a, b) = lgSplit rest
  (x :: a, y :: b)

groupSortKey : List ((String, Int), OriginClause) ->
  List ((String, Int), OriginClause)
groupSortKey [] = []
groupSortKey [x] = [x]
groupSortKey xs =
  let (a, b) = lgSplit xs
  groupMergeKey (groupSortKey a) (groupSortKey b)

groupMergeKey : List ((String, Int), OriginClause) ->
  List ((String, Int), OriginClause) ->
  List ((String, Int), OriginClause)
groupMergeKey [] ys = ys
groupMergeKey xs [] = xs
groupMergeKey ((x@((k, i), _)) :: xs) ((y@((l, j), _)) :: ys) =
  match stringCompare k l
    Lt => x :: groupMergeKey xs (y :: ys)
    Gt => y :: groupMergeKey (x :: xs) ys
    Eq =>
      if i <= j then
        x :: groupMergeKey xs (y :: ys)
      else
        y :: groupMergeKey (x :: xs) ys

groupRuns : List ((String, Int), OriginClause) -> List (Int, List OriginClause)
groupRuns [] = []
groupRuns (((key, i), row) :: rest) =
  let (rows, others) = groupSpan key rest
  (i, row :: rows) :: groupRuns others

groupSpan : String ->
  List ((String, Int), OriginClause) ->
  (List OriginClause, List ((String, Int), OriginClause))
groupSpan _ [] = ([], [])
groupSpan key ((row@((next, _), clause)) :: rest) =
  if key == next then
    let (rows, others) = groupSpan key rest
    (clause :: rows, others)
  else
    ([], row :: rest)

groupSortIndex : List (Int, List OriginClause) -> List (Int, List OriginClause)
groupSortIndex [] = []
groupSortIndex [x] = [x]
groupSortIndex xs =
  let (a, b) = lgSplit xs
  groupMergeIndex (groupSortIndex a) (groupSortIndex b)

groupMergeIndex : List (Int, List OriginClause) ->
  List (Int, List OriginClause) ->
  List (Int, List OriginClause)
groupMergeIndex [] ys = ys
groupMergeIndex xs [] = xs
groupMergeIndex ((x@(i, _)) :: xs) ((y@(j, _)) :: ys) =
  if i <= j then
    x :: groupMergeIndex xs (y :: ys)
  else
    y :: groupMergeIndex (x :: xs) ys

groupToBind : (Int, List OriginClause) -> (SymbolOrigin, CBind)
groupToBind (_, (first@(OriginClause origin name _ site bid)) :: rows) =
  (origin, CBind name (map clauseOf (first :: rows)) site bid)
groupToBind _ = panic "symbol origin: empty clause group"

clauseOf : OriginClause -> CClause
clauseOf (OriginClause _ _ clause _ _) = clause

-- ── typeclass impls / interface defaults (slice 5) ─────────────────────────
-- Mirror eval.mdk's `declImplEntries` exactly: build the iface dispatch-position
-- table once, then emit one CImplEntry per impl-method clause (tagged by the
-- impl's concrete type head) and per interface default (untagged fallback).  The
-- method BODY is lowered to CExpr; the tag / positions / score are pure AST
-- computations shared with eval.mdk through types/dispatch_keys.mdk so the Core IR
-- stays Ty-free.  Lowering installs nothing: the Core-IR interpreter's reqCount
-- tables are installed by its drivers (`cevalMainOf`, `cevalOutputOf`), which
-- `cevalProgram` cannot do itself because it is handed a CProgram with no decls.

-- ── the declared impls, read off the impl DECLS ────────────────────────────────
-- One row per DECLARED impl: (iface identity, iface, head tag, canonical impl key).
-- `lowerDeclImpl` projects a `DImpl` to one `CImplEntry` per method it defines, so an
-- impl that inherits every method has no entry of its own; this table still lists it.
-- The head tag and key are computed exactly as `lowerImplMethod` computes an entry's
-- (`optionOr noneHeadTag (headTyconHead tys)`, `implRouteKeyWord implOrigin iface tys
-- None`), matched arm-for-arm with `lowerDeclImpl`, `DAttrib` unwrapping included
-- (#1037).  Its reader is `llvm_emit.preludeImplSymbols`, which needs the prelude's
-- own instances by key.
export
ifaceImplHeadTable : List Decl -> List (String, String, String, String)
ifaceImplHeadTable prog = flatMap ifaceImplHeadEntries prog

ifaceImplHeadEntries : Decl -> List (String, String, String, String)
-- #1037: matched arm-for-arm with `lowerDeclImpl`, which now unwraps `DAttrib` too.
ifaceImplHeadEntries (DAttrib _ d) = ifaceImplHeadEntries d
ifaceImplHeadEntries (DImpl { iface = ifaceName, implOrigin = o, tys = typeArgs, ... }) = [
  (
    ifaceIdentity o ifaceName,
    ifaceName,
    optionOr noneHeadTag (headTyconHead typeArgs),
    implRouteKeyWord o ifaceName typeArgs None,
  ),
]
ifaceImplHeadEntries _ = []

-- ── emitted impl symbols: the one rule, and its collision guard (#1950) ───────
-- An impl method is emitted as `mdk_impl_<tag>_<method>`, where `<tag>` is the
-- encoded head tag when that head is the SOLE impl of (method, head), and otherwise
-- the encoded canonical dispatch key (the key that tells apart same-head impls whose
-- type arguments differ).  `stampImplSymbols` is
-- the only place that rule is written: it stamps every entry with its `ImplSym`, and
-- both emitters read the stamp.  The encoding is `private_mangle.injectiveIdent`,
-- which is injective, so two distinct keys can never reach one symbol through the
-- key arm.  The count of distinct keys at a (method, head) is over the entries of
-- the one lowered program, supplied and inherited alike, each key counted once (the
-- joint prelude+module list duplicates each prelude impl, and a multi-clause impl
-- contributes several entries sharing one key).
--
-- [pins] are (method, key, symTag) rows fixed by an earlier lowering whose object is
-- being linked against: the standalone prelude object (`llvm_emit_modules_main`'s
-- program half).  An entry named by a pin takes the pinned tag instead of the
-- whole-program answer, because a program impl that joins a prelude (method, head)
-- must not rename a symbol `prelude.o` already exports.
export
stampImplSymbols : List (String, String, String) -> CProgram -> CProgram
stampImplSymbols pins program = stampImplSymbolsWith False pins program

-- `stampImplSymbols`, or with [byKey] every entry named by its canonical key:
-- a unit cannot count the keys the other units hold at a head, so it takes the
-- name that needs no count.
stampImplSymbolsWith : Bool ->
  List (String, String, String) ->
  CProgram ->
  CProgram
stampImplSymbolsWith byKey pins (CProgram groups ctorArs ctorTypes impls mctx facts) =
  let rows = map implEntryRow impls
  let collide =
    if byKey then
      omFromNames (map ((m, tag, _) => implHeadKey m tag) rows) omEmpty
    else
      collidingHeads rows omEmpty omEmpty
  let pinned = pinTable pins omEmpty
  CProgram
    groups
    ctorArs
    ctorTypes
    (map (stampEntry collide pinned) impls)
    mctx
    facts

-- (method, head tag, canonical key) of an entry of either kind
implEntryRow : CImplEntry -> (String, String, String)
implEntryRow (CImplEntry m _ _ (CImplTagged tag key _ _ _ _ _)) = (m, tag, key)
implEntryRow (CImplEntry m _ _ (CImplDefault _ tag key _ _ _ _)) = (m, tag, key)

pinTable : List (String, String, String) -> OrdMap String -> OrdMap String
pinTable [] acc = acc
pinTable ((m, key, tag) :: rest) acc =
  pinTable rest (omInsert (implHeadKey m key) tag acc)

stampEntry : OrdMap Unit -> OrdMap String -> CImplEntry -> CImplEntry
stampEntry collide pinned (CImplEntry m s d (CImplTagged tag key iface _ pos pats body)) =
  CImplEntry
    m
    s
    d
    (CImplTagged
      tag
      key
      iface
      (ImplSym (implSymTagFor collide pinned m tag key) "" "")
      pos
      pats
      body)
stampEntry collide pinned (CImplEntry m s d (CImplDefault w tag key _ pos pats body)) =
  CImplEntry
    m
    s
    d
    (CImplDefault
      w
      tag
      key
      (ImplSym
        (implSymTagFor collide pinned m tag key)
        (injectiveIdent w)
        (injectiveIdent key))
      pos
      pats
      body)

implSymTagFor : OrdMap Unit ->
  OrdMap String ->
  String ->
  String ->
  String ->
  String
implSymTagFor collide pinned method tag key =
  match omLookup (implHeadKey method key) pinned
    Some pinnedTag => pinnedTag
    None => implSymTagOf collide method tag key

-- the SYMBOL tag of an entry that is not pinned: the encoded head tag when it is the
-- sole impl of (method, head), else the encoded canonical key.
implSymTagOf : OrdMap Unit -> String -> String -> String -> String
implSymTagOf collide method tag key =
  if omHasKey (implHeadKey method tag) collide then
    injectiveIdent key
  else
    injectiveIdent tag

-- The (method, head tag) pairs carrying >= 2 DISTINCT canonical keys, computed once
-- in O(n log n) through the weight-balanced tree.
collidingHeads : List (String, String, String) ->
  OrdMap String ->
  OrdMap Unit ->
  OrdMap Unit
collidingHeads [] _ acc = acc
collidingHeads ((m, tag, key) :: rest) firstKey acc =
  match omLookup (implHeadKey m tag) firstKey
    None => collidingHeads rest (omInsert (implHeadKey m tag) key firstKey) acc
    Some k0 =>
      if k0 == key then
        collidingHeads rest firstKey acc
      else
        collidingHeads rest firstKey (omInsert (implHeadKey m tag) () acc)

-- `\n` cannot occur in a method name, a head tag or a route word, so this is an
-- injective rendering of the pair and safe as a map key.
implHeadKey : String -> String -> String
implHeadKey m tag = "\{m}\n\{tag}"

-- lowerImpls against a PRE-BUILT dispatch table — the multi-module driver builds
-- one `disp` from all modules' decls jointly (an impl in module B for an interface
-- in the prelude needs the prelude's dispatch positions), then lowers each
-- module's impls against it.
-- [arities] is `declaredMethodArities` of every module's decls, built jointly for
-- the same reason.
export
lowerImplsWithFacts : ProgramFacts ->
  List ((String, String, String), List Int) ->
  OrdMap Int ->
  OrdMap Int ->
  Option DispositionTable ->
  List Decl ->
  List CImplEntry
lowerImplsWithFacts facts disp reqCounts arities dispositions prog =
  map
    (refoldImpl noLetCheck)
    (lowerImplsRaw facts disp reqCounts arities dispositions (_ => True) prog)

-- Whether an interface lowers its inherited defaults for the instance with a
-- key.  A unit lowers them for the instances it declares: every other instance
-- has its entries in the unit that declares it.  A whole program lowers them
-- for every instance a linked library does not own, since the library's own
-- entry is linked instead.
heirsOf : LinkedRows -> List Decl -> String -> Bool
heirsOf linked prog =
  if isSome linked.linkedUnit then
    let own = declaredInstanceWords prog
    word => omHasKey word own
  else
    let owned = linkedInstanceKeys linked
    word => not (omHasKey word owned)

-- The instance key of every `impl` [prog] declares.
declaredInstanceWords : List Decl -> OrdMap Unit
declaredInstanceWords prog = omFromNames (flatMap wordOf prog) omEmpty
  where
    wordOf (DAttrib _ d) = wordOf d
    wordOf (DImpl { iface = ifaceName, implOrigin = o, tys = typeArgs, ... }) =
      [implRouteKeyWord o ifaceName typeArgs None]
    wordOf _ = []

lowerImplsRaw : ProgramFacts ->
  List ((String, String, String), List Int) ->
  OrdMap Int ->
  OrdMap Int ->
  Option DispositionTable ->
  (String -> Bool) ->
  List Decl ->
  List CImplEntry
lowerImplsRaw facts disp reqCounts arities dispositions heir prog =
  flatMap
    (lowerDeclImpl
      facts
      (positionsIndex disp)
      reqCounts
      arities
      dispositions
      heir)
    prog

-- The instance keys of [linked], as a set.
linkedInstanceKeys : LinkedRows -> OrdMap Unit
linkedInstanceKeys linked =
  omFromNames
    (map ((i : LinkedInstance) => i.liKey) linked.linkedInstances)
    omEmpty

-- `disp` re-keyed once per program: `lookupPositions` scans it per impl method and per
-- interface default, and an interface's own rows grow with its method count.  Keys are
-- `<iface>#<method>` (`#` occurs in neither); the first row for a key wins, as in the scan.
data PositionsIndex = PositionsIndex {
  -- tier 1, rows that carry an interface identity
  pxIdentity : OrdMap (List Int),
  -- tier 2, the bare interface spelling
  pxSpelling : OrdMap (List Int),
}

positionsIndex : List ((String, String, String), List Int) -> PositionsIndex
positionsIndex rows = positionsIndexGo rows (PositionsIndex omEmpty omEmpty)

positionsIndexGo : List ((String, String, String), List Int) ->
  PositionsIndex ->
  PositionsIndex
positionsIndexGo [] acc = acc
positionsIndexGo (((ident, iface, m), p) :: rest) acc =
  positionsIndexGo
    rest
    (PositionsIndex
      (if ident == "" then
        acc.pxIdentity
      else
        insertFirst "\{ident}#\{m}" p acc.pxIdentity)
      (insertFirst "\{iface}#\{m}" p acc.pxSpelling))

insertFirst : String -> List Int -> OrdMap (List Int) -> OrdMap (List Int)
insertFirst k p m = match omLookup k m
  Some _ => m
  None => omInsert k p m

-- `lookupPositions` over the index: the identity tier answers only a query that carries
-- an identity, then the spelling tier, then the `[0]` miss default.
positionsOf : PositionsIndex -> String -> String -> String -> List Int
positionsOf ix ident iface m =
  match if ident == "" then None else omLookup "\{ident}#\{m}" ix.pxIdentity
    Some p => p
    None => optionOr [0] (omLookup "\{iface}#\{m}" ix.pxSpelling)

lowerDeclImpl : ProgramFacts ->
  PositionsIndex ->
  OrdMap Int ->
  OrdMap Int ->
  Option DispositionTable ->
  (String -> Bool) ->
  Decl ->
  List CImplEntry
lowerDeclImpl facts disp reqCounts arities dt heir decl0 = go decl0
  where
    -- #1037: an attribute is metadata: it must never change which impls exist.  A
    -- decl attribute parses to `DAttrib attrs <decl>` (parser.parseAttrib wraps ANY
    -- decl), so `@deprecated "…" impl Speak Cat where …` reaches here as a DAttrib and
    -- fell through to `_ => []`: the impl contributed ZERO entries and simply VANISHED
    -- from the program's impl set.  Native then had an impl-less interface-with-default
    -- and SIGSEGV'd through #948's arm-less dispatcher; eval's `declImplEntries` has the
    -- same shape and silently answered from the interface default instead.
    go (DAttrib _ d) = go d
    -- B-2.2-e: `implOrigin` is bound here purely to reach `lowerImplMethod`'s route
    -- word (the definition side of the identity-bearing key `keyForSite` stamps at the
    -- call site).  Matched arm-for-arm by `eval.declImplEntries`, which threads the
    -- same field for the same reason.
    go (DImpl { iface = ifaceName, implOrigin = o, tys = typeArgs, methods, ... }) =
      flatMap (lowerImplMethod facts disp arities o ifaceName typeArgs) methods
    -- An interface lowers one entry for each default per instance the table says
    -- inherits it — lowered HERE, beside the interface's other code, because the body
    -- is the interface module's (its names resolve there).  Every inherited slot
    -- therefore has its own entry, and no engine is left to choose a default.  The interface word is read straight off `DInterface.ifaceOrigin`
    -- (resolve stamps it in `elaborateModules`' preamble — `stampGraphTyOrigins`), the
    -- same spelling the table's producer keys the slot by.
    go (DInterface { name = ifaceName, ifaceOrigin = o, methods, ... }) =
      match dt
        Some t =>
          flatMap
            (lowerInheritedDefault
              facts
              disp
              reqCounts
              arities
              t
              heir
              o
              ifaceName)
            methods
        None => []
    go _ = []

lowerImplMethod : ProgramFacts ->
  PositionsIndex ->
  OrdMap Int ->
  TyConOrigin ->
  String ->
  List Ty ->
  ImplMethod ->
  List CImplEntry
lowerImplMethod facts disp arities o ifaceName typeArgs (ImplMethod mname pats body) =
  let tag = optionOr noneHeadTag (headTyconHead typeArgs)
  let key = implRouteKeyWord o ifaceName typeArgs None
  -- #1113 Phase 4: identity-keyed admissibility lookup — the LOCKSTEP peer of
  -- `eval.implMethodEntry`'s identical line.  `o` is already bound for `key`, so
  -- both consumers pay nothing.  These are the ONLY two `positionsOf` call
  -- sites, and `CImplTagged`'s `positions` is where the answer is FROZEN.
  let positions = positionsOf disp (ifaceIdentity o ifaceName) ifaceName mname
  map
    (clause =>
      CImplEntry
        mname
        (tyvarsInArgs typeArgs)
        (declaredArityOr arities (ifaceWordOfKey key) mname (fst clause))
        (CImplTagged
          tag
          key
          (ifaceWordOf o ifaceName)
          noImplSym
          positions
          (fst clause)
          (snd clause)))
    (lowerOrClause facts pats body)

lowerInheritedDefault : ProgramFacts ->
  PositionsIndex ->
  OrdMap Int ->
  OrdMap Int ->
  DispositionTable ->
  (String -> Bool) ->
  TyConOrigin ->
  String ->
  IfaceMethod ->
  List CImplEntry
lowerInheritedDefault _ _ _ _ _ _ _ _ (IfaceMethod _ _ None _) = []
lowerInheritedDefault facts disp reqCounts arities dt heir o ifaceName (IfaceMethod mname _ (Some (MethodDefault clauses)) _) =
  flatMap
    (c => match c
      FunClause pats body =>
        lowerDefaultClause
          facts
          disp
          reqCounts
          arities
          dt
          heir
          o
          ifaceName
          mname
          pats
          body)
    clauses

lowerDefaultClause : ProgramFacts ->
  PositionsIndex ->
  OrdMap Int ->
  OrdMap Int ->
  DispositionTable ->
  (String -> Bool) ->
  TyConOrigin ->
  String ->
  String ->
  List Pat ->
  Expr ->
  List CImplEntry
lowerDefaultClause facts disp reqCounts arities dt heir o ifaceName mname pats body =
  let ifaceWord = ifaceWordOf o ifaceName
  let heirs =
    filter (shape => heir shape.isWord) (inheritorsOf ifaceWord mname dt)
  if isEmptyL heirs then
    []
  else
    let positions = positionsOf disp (ifaceIdentity o ifaceName) ifaceName mname
    let nMethodDicts = leadingDictParams pats
    let receiver = "$dict_\{mname}_\{intToString nMethodDicts}"
    let clauses =
      lowerErasedClause
        facts
        (map eraseBytePat (drop nMethodDicts pats ++ lamParams body))
        (underLam body)
    let spec =
      shape => DefaultRow {
        drSelf = defaultReceiverDict mname,
        drReceiver = receiver,
        drIface = ifaceWord,
        drWord = shape.isWord,
        drSupers = receiverFields receiver 0 (ifaceSuperCount ifaceWord dt),
        drReqs =
          receiverFields
            receiver
            (ifaceSuperCount ifaceWord dt)
            (optionOr 0 (omLookup shape.isWord reqCounts)),
      }
    flatMap
      (clause =>
        let params =
          take nMethodDicts pats
            ++ [PVar receiver (Loc "" 0 0 0 0) noBinderId]
            ++ fst clause
        map
          (shape =>
            CImplEntry
              mname
              (tyvarsInArgs shape.isTys)
              (declaredArityOr arities ifaceWord mname params)
              (CImplDefault
                ifaceWord
                (optionOr noneHeadTag (headTyconHead shape.isTys))
                shape.isWord
                noImplSym
                positions
                params
                (specializeRow (spec shape) (snd clause))))
          heirs)
      clauses

-- A lambda's value parameters and lowered body.  Its parameters holding
-- or-patterns are tested by a decision whose miss is a non-exhaustive match: a
-- lambda is one clause, so no next clause exists to fall to.
orDefaultParams : ProgramFacts -> List Pat -> Expr -> (List Pat, CExpr)
orDefaultParams facts rawPats body =
  let pats = map eraseBytePat rawPats
  if any patHasOr pats then
    orTested facts pats (lower facts body) []
  else
    (pats, lower facts body)

-- Fresh parameters for [pats] and a decision over their candidates sharing
-- [body], then [tail]'s arms.
orTested : ProgramFacts -> List Pat -> CExpr -> List CArm -> (List Pat, CExpr)
orTested facts pats body tail =
  let (params, scrut, pat) = orParams pats
  (params, orDecision facts (NoArm noDeclLoc) scrut pat body tail)

-- One inheriting instance's entry for a default is the default's body lowered once
-- and specialized to that instance.  The entry takes the default's method-level
-- dictionaries, then its RECEIVER -- the dictionary of the instance whose slot it
-- fills, handed over by whichever call selected this entry -- then the default's
-- value patterns (and, for a point-free default, its lambda's).  The receiver sits
-- where a supplied method's first `requires` dictionary sits and is named like one,
-- so every engine's count of an entry's leading dictionaries covers it; an engine
-- differs only in passing the selecting dictionary itself there rather than the
-- dictionary's `requires`.
--
-- The entry is reached only through its instance's word, so the receiver IS that
-- instance's dictionary: a call in the body to a method of the same interface on the
-- receiver goes straight to the instance's own entry for it (supplied or inherited),
-- its `requires` read out of the receiver.  Everything else, a superclass call in
-- particular, still reads the receiver, so it answers with the dictionary the caller
-- built.
data DefaultRow = DefaultRow {
  -- the receiver name the body's evidence was rendered to (`defaultReceiverDict`)
  drSelf : String,
  -- the entry's receiver parameter
  drReceiver : String,
  -- the interface's word, which a sibling call carries
  drIface : String,
  -- the inheriting instance's word
  drWord : String,
  -- the receiver's super dictionaries, then its `requires`, as projections of it
  drSupers : List Route,
  drReqs : List Route,
}

-- projections [from, from + n) of the dictionary named [recv]: a dictionary stores
-- its supers, then its `requires`
receiverFields : String -> Int -> Int -> List Route
receiverFields recv from n =
  map (i => RProj (RDict recv) [i]) (range from (from + n))

specializeRow : DefaultRow -> CExpr -> CExpr
specializeRow row (CMethod name (MethodEvidence iface arity route implRoutes methRoutes)) =
  if iface == row.drIface && isReceiverRoute row route then
    CMethod
      name
      (MethodEvidence
        iface
        arity
        (RKey row.drWord [] row.drSupers)
        row.drReqs
        (map (renameReceiver row) methRoutes))
  else
    CMethod
      name
      (MethodEvidence
        iface
        arity
        (renameReceiver row route)
        (map (renameReceiver row) implRoutes)
        (map (renameReceiver row) methRoutes))
specializeRow row (CDict name routes) =
  CDict name (map (renameReceiver row) routes)
specializeRow row (CVar x addr) =
  if x == row.drSelf then CVar row.drReceiver addr else CVar x addr
specializeRow _ (CLit l) = CLit l
specializeRow row (CApp f xs site) =
  CApp (specializeRow row f) (map (specializeRow row) xs) site
specializeRow row (CLam pats body) = CLam pats (specializeRow row body)
specializeRow row (CLet r pat e1 e2) =
  CLet r pat (specializeRow row e1) (specializeRow row e2)
specializeRow row (CLetGroup binds body) =
  CLetGroup (map (specializeBind row) binds) (specializeRow row body)
specializeRow row (CMatch scrut arms) =
  CMatch (specializeRow row scrut) (map (specializeArm row) arms)
specializeRow row (CDecision scrut arms tree) =
  CDecision (specializeRow row scrut) (map (specializeArm row) arms) tree
specializeRow row (CIf c t e) =
  CIf (specializeRow row c) (specializeRow row t) (specializeRow row e)
specializeRow row (CBinPrim op l r tag site) =
  CBinPrim op (specializeRow row l) (specializeRow row r) tag site
specializeRow row (CUnOp op x tag loc) = CUnOp op (specializeRow row x) tag loc
specializeRow row (CTuple es) = CTuple (map (specializeRow row) es)
specializeRow row (CList es) = CList (map (specializeRow row) es)
specializeRow row (CRecord name fields) =
  CRecord name (map (specializeField row) fields)
specializeRow row (CFieldAccess ex f n o) =
  CFieldAccess (specializeRow row ex) f n o
specializeRow row (CRecordUpdate name base fields) =
  CRecordUpdate name (specializeRow row base) (map (specializeField row) fields)
specializeRow row (CVariantUpdate con base fields) =
  CVariantUpdate con (specializeRow row base) (map (specializeField row) fields)
specializeRow row (CArray es) = CArray (map (specializeRow row) es)
specializeRow row (CRangeList lo hi incl) =
  CRangeList (specializeRow row lo) (specializeRow row hi) incl
specializeRow row (CRangeArray lo hi incl) =
  CRangeArray (specializeRow row lo) (specializeRow row hi) incl
specializeRow row (CBlock stmts) = CBlock (map (specializeStmt row) stmts)
specializeRow row (CStatic e) = CStatic (specializeRow row e)

specializeBind : DefaultRow -> CBind -> CBind
specializeBind row (CBind n clauses site bid) =
  CBind n (map (specializeClause row) clauses) site bid

specializeClause : DefaultRow -> CClause -> CClause
specializeClause row (CClause pats body) = CClause pats (specializeRow row body)

specializeArm : DefaultRow -> CArm -> CArm
specializeArm row (CArm pat guards body) =
  CArm pat (map (specializeGuard row) guards) (specializeRow row body)
specializeArm row (CArmAlt pat guards owner) =
  CArmAlt pat (map (specializeGuard row) guards) owner

specializeGuard : DefaultRow -> CGuard -> CGuard
specializeGuard row (CGBool e) = CGBool (specializeRow row e)
specializeGuard row (CGBind p e) = CGBind p (specializeRow row e)

specializeStmt : DefaultRow -> CStmt -> CStmt
specializeStmt row (CSExpr e) = CSExpr (specializeRow row e)
specializeStmt row (CSLet r pat e) = CSLet r pat (specializeRow row e)
specializeStmt row (CSAssign x e) = CSAssign x (specializeRow row e)

specializeField : DefaultRow -> CField -> CField
specializeField row (CField k o e) = CField k o (specializeRow row e)

-- the receiver itself, not a projection of it
isReceiverRoute : DefaultRow -> Route -> Bool
isReceiverRoute row (RDict d) = d == row.drSelf
isReceiverRoute row (RDictFwd d) = d == row.drSelf
isReceiverRoute _ _ = False

renameReceiver : DefaultRow -> Route -> Route
renameReceiver row (RDict d) =
  RDict (if d == row.drSelf then row.drReceiver else d)
renameReceiver row (RDictFwd d) =
  RDictFwd (if d == row.drSelf then row.drReceiver else d)
renameReceiver row (RKey k reqs sups) =
  RKey k (map (renameReceiver row) reqs) (map (renameReceiver row) sups)
renameReceiver row (RProj r path) = RProj (renameReceiver row r) path
renameReceiver _ RNone = RNone
renameReceiver _ (RScalar t) = RScalar t

-- Each instance's `requires` count, keyed by its word: the length of the segment its
-- dictionary stores after its supers.  Built from every module's impls, because an
-- instance can inherit a default declared in another module.
export
instanceReqCounts : List Decl -> OrdMap Int
instanceReqCounts decls = instanceReqCountsGo decls omEmpty

instanceReqCountsGo : List Decl -> OrdMap Int -> OrdMap Int
instanceReqCountsGo [] acc = acc
instanceReqCountsGo ((DAttrib _ d) :: rest) acc =
  instanceReqCountsGo (d :: rest) acc
instanceReqCountsGo ((DImpl { iface, tys, reqs, implOrigin, ... }) :: rest) acc =
  instanceReqCountsGo
    rest
    (omInsert (implRouteKeyWord implOrigin iface tys None) (listLen reqs) acc)
instanceReqCountsGo (_ :: rest) acc = instanceReqCountsGo rest acc

-- a default body's leading lambda parameters, and the body under them
lamParams : Expr -> List Pat
lamParams (ELoc _ e) = lamParams e
lamParams (ELam ps _) = ps
lamParams _ = []

underLam : Expr -> Expr
underLam (ELoc _ e) = underLam e
underLam (ELam _ b) = b
underLam e = e

-- An interface method's declared value arity, keyed by `ifaceMethodArityKey`.
export
declaredMethodArities : List Decl -> OrdMap Int
declaredMethodArities prog =
  omFromPairs (map declaredArityRow (methodIfaceTable prog)) omEmpty

declaredArityRow : (String, (String, String, Int)) -> (String, Int)
declaredArityRow (mname, (_, ifaceWord, arity)) =
  (ifaceMethodArityKey ifaceWord mname, arity)

-- The declared value arity of [mname] in the interface [ifaceWord] names, or the
-- value arity of the entry's own parameters [pats] when the lowered declarations
-- do not include that interface.
declaredArityOr : OrdMap Int -> String -> String -> List Pat -> Int
declaredArityOr arities ifaceWord mname pats =
  match omLookup (ifaceMethodArityKey ifaceWord mname) arities
    Some n => n
    None => listLen pats - leadingDictParams pats

-- Declaration-derived results and callback positions, keyed by the qualified
-- interface word. A method result uses only the head parameter; callbacks keep
-- the signature's full parameter set, including non-head element parameters.
methodResultFacts : List Decl -> List MethodResultFact
methodResultFacts prog = flatMap ifaceMethodResultFacts prog

ifaceMethodResultFacts : Decl -> List MethodResultFact
ifaceMethodResultFacts (DAttrib _ d) = ifaceMethodResultFacts d
ifaceMethodResultFacts (DInterface { name, ifaceOrigin, typarams, methods, ... }) =
  map (methodResultFact (ifaceWordOf ifaceOrigin name) typarams) methods
ifaceMethodResultFacts _ = []

methodResultFact : String -> List String -> IfaceMethod -> MethodResultFact
methodResultFact iface params (IfaceMethod method ty _ _) = MethodResultFact {
  iface = iface,
  method = method,
  returnsHead = tyMentionsParams (methodResultTy ty) (headParamOnly params),
  callbackPositions = selfFnPositions 0 (methodArgTys ty) params,
  valueArity = listLen (methodArgTys ty),
}

-- Only the HEAD (first) interface type parameter — the one whose concrete
-- instantiation names the impl's dispatch/head tag (`headTyconHead typeArgs`
-- takes typeArgs[0]).  A method's result is the self/container type ONLY when it
-- mentions THIS param; the emitter then types the RKey result as `tagToLTy
-- headTag`.  A multi-param interface (`Ix c v`) whose result mentions a NON-head
-- param (`v`, the element) is NOT self-returning: typing its Char/element result
-- as `tagToLTy headTag` (e.g. LTStr for `impl Ix String Char`) would route a
-- downstream `==` through @mdk_string_eq, dereferencing a Char immediate as a
-- String pointer → SIGSEGV.  (Previously ALL typeParams were checked, mis-marking
-- `ix` self-returning and mis-typing its array-slot Char result.)
headParamOnly : List String -> List String
headParamOnly [] = []
headParamOnly (p :: _) = [p]

-- the RESULT type of a method type: the final tail after stripping the TyFun
-- argument chain (and any leading constraint/effect wrappers).
methodResultTy : Ty -> Ty
methodResultTy (TyConstrained _ t) = methodResultTy t
methodResultTy (TyEffect _ _ t) = methodResultTy t
methodResultTy (TyFun _ b) = methodResultTy b
methodResultTy (TyQual t _ _) = methodResultTy t
methodResultTy t = t

-- does a type mention one of the given interface type-parameter names? (the
-- result-side twin of `dispatch_keys.mdk`'s non-exported `tyMentions`).
tyMentionsParams : Ty -> List String -> Bool
tyMentionsParams (TyVar n) params = contains n params
tyMentionsParams (TyCon { tyConName = _ }) _ = False
tyMentionsParams (TyApp a b) params =
  tyMentionsParams a params || tyMentionsParams b params
tyMentionsParams (TyFun a b) params =
  tyMentionsParams a params || tyMentionsParams b params
tyMentionsParams (TyTuple ts) params =
  anyList (t => tyMentionsParams t params) ts
tyMentionsParams (TyEffect _ _ t) params = tyMentionsParams t params
-- A bare row atom (#997) has no wrapped type, but a bare tail var (`<e>`,
-- no labels) IS a mention of that name, same as a bare `TyVar` above.
-- Intentional cross-file duplicate of dispatch_keys.mdk's tyMentions TyRow clause;
-- not consolidating (tiny helper / divergent-by-design untyped-eval vs
-- typed-core-IR pair — same precedent as typecheck.mdk's and doc.mdk's
-- ppEffAtomTy).
-- lint-disable-next-line rule-duplicate-body
tyMentionsParams (TyRow _ tail _) params = anyList (v => contains v params) tail
tyMentionsParams (TyAuth _ _) _ = False
tyMentionsParams (TyConstrained _ t) params = tyMentionsParams t params
tyMentionsParams (TyNamed _ t _) params = tyMentionsParams t params
tyMentionsParams (TyQual t _ _) params = tyMentionsParams t params

-- the argument types of a method type (the a's of `a -> a -> … -> r`).
methodArgTys : Ty -> List Ty
methodArgTys (TyConstrained _ t) = methodArgTys t
methodArgTys (TyEffect _ _ t) = methodArgTys t
methodArgTys (TyFun (TyNamed _ a _) b) = a :: methodArgTys b
methodArgTys (TyFun a b) = a :: methodArgTys b
methodArgTys (TyCon {} | TyVar _ | TyApp _ _ | TyTuple _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _) =
  []

-- ── method → (interface, full-arity) table (native backend: default methods) ─
-- Per interface method name: the interface it belongs to and its full argument
-- arity (from the declared signature `a -> b -> … -> r`).  The LLVM emitter reads
-- it to emit an interface DEFAULT method (a `CImplDefault` body the type's `impl`
-- did not override): the arity drives eta-expansion of a point-free default
-- (`filter p = filterMap …` is arity-1 point-free but the method is arity-2), and
-- the interface name lets the emitter recognise inner SAME-interface method calls
-- in the default body and re-stamp them to the concrete dispatch tag (so the
-- partially-applied inner `filterMap` lowers to a direct `@mdk_impl_<tag>_filterMap`
-- call instead of an un-dispatchable arg-tag fallback).  Keyed by BARE method name
-- ROW SHAPE, #1450/#1668: each row is `(method, (ifaceName, ifaceWord, arity))`.
-- The row COUNT and the `(ifaceName, arity)` pair are UNCHANGED -- `makeEmitInput`
-- projects the pair straight back out for the existing bare-name index, so the
-- INTERFACE leg above keeps its current bare spelling and its current answers.
-- The third component is ADDITIVE: `ifaceWordOf implOrigin ifaceName`, the
-- DECLARATION identity of the interface (`"zmod::IZ"`; the bare name when no origin
-- is stamped, i.e. single-file, where a cross-module collision cannot exist).  It
-- lets the emitter index the ARITY leg by interface DECLARATION instead of by bare
-- method name -- which is the whole of #1450 / #1668: two modules declaring
-- same-spelled methods on unrelated interfaces collapse to ONE bare-name row, and
-- whichever declaration lands last silently supplies BOTH impls' emitted arity.
export
methodIfaceTable : List Decl -> List (String, (String, String, Int))
methodIfaceTable prog = flatMap ifaceMethodArityEntries prog

ifaceMethodArityEntries : Decl -> List (String, (String, String, Int))
-- #1037
ifaceMethodArityEntries (DAttrib _ d) = ifaceMethodArityEntries d
ifaceMethodArityEntries (DInterface { name = ifaceName, ifaceOrigin = o, methods, ... }) =
  map (m => ifaceMethodArityEntry (ifaceWordOf o ifaceName) ifaceName m) methods
ifaceMethodArityEntries _ = []

ifaceMethodArityEntry : String ->
  String ->
  IfaceMethod ->
  (String, (String, String, Int))
ifaceMethodArityEntry ifaceWord ifaceName (IfaceMethod mname mty _ _) =
  (mname, (ifaceName, ifaceWord, listLen (methodArgTys mty)))

-- The program's method-context table (`core_ir.CProgram`): each interface method
-- whose declared `=>` context has a slot, with that slot count, keyed like the
-- qualified rows of `ifaceMethodArityKey`.
methodContextSlotCounts : List Decl -> List (String, Int)
methodContextSlotCounts prog = flatMap methodContextRows prog

methodContextRows : Decl -> List (String, Int)
methodContextRows (DAttrib _ d) = methodContextRows d
methodContextRows (DInterface { name = ifaceName, ifaceOrigin = o, methods, ... }) =
  flatMap (m => methodContextRow (ifaceWordOf o ifaceName) m) methods
methodContextRows _ = []

methodContextRow : String -> IfaceMethod -> List (String, Int)
methodContextRow ifaceWord (IfaceMethod mname mty _ _) =
  match listLen (methodLevelConstraints mty)
    0 => []
    n => [(ifaceMethodArityKey ifaceWord mname, n)]

-- ── constructor → DECLARED field type-head names (native backend, Gap E2) ────
-- Per data-constructor name: the head type-name of each declared field, IN
-- DECLARED ORDER (e.g. `Rect Float Float` → ("Rect", ["Float","Float"])).  The
-- LLVM emitter (`bindFields`) reads it to type a match-bound field VARIABLE from
-- the ctor's declared field type (an untyped field read as Int is integer arith
-- on a boxed-Float word → SIGSEGV; Gap E2).  A field whose type is not a simple
-- type-constructor head (polymorphic `TyVar`, applied/function/tuple types) maps
-- to "", which the emitter reads as no scalar type: only fields with a known
-- scalar head (Float/Bool/Int/…) are typed by this table.  Both positional
-- (`ConPos`) and named-field (`ConNamed`) payloads are covered, in the same
-- DECLARED order the cell layout stores.
export
ctorFieldTypeNames : List Decl -> List (String, List String)
ctorFieldTypeNames prog = flatMap ctorFieldTypeEntries prog

ctorFieldTypeEntries : Decl -> List (String, List String)
ctorFieldTypeEntries (DData { dataCtors = variants }) =
  map variantFieldTypeEntry variants
ctorFieldTypeEntries (DNewtype { newtypeCtor = con, newtypeFieldTy = fieldTy }) =
  [(con, [tyHeadName fieldTy])]
ctorFieldTypeEntries (DAttrib _ d) = ctorFieldTypeEntries d
ctorFieldTypeEntries _ = []

variantFieldTypeEntry : Variant -> (String, List String)
variantFieldTypeEntry (Variant name (ConPos tys)) = (name, map tyHeadName tys)
variantFieldTypeEntry (Variant name (ConNamed fields _)) =
  (name, map fieldTyHeadName fields)

fieldTyHeadName : Field -> String
fieldTyHeadName (Field _ ty) = tyHeadName ty

-- the head type-CONSTRUCTOR name of a field type, or "" if it has no simple head
-- (TyVar / TyFun / TyTuple / applied types) — the emitter treats "" as "unknown".
tyHeadName : Ty -> String
tyHeadName (TyCon { tyConName = n }) = n
-- A type VARIABLE head (`a` in `Num a => a -> a`) yields its var name.  A var name
-- (lowercase) is not a known scalar, so `fieldNameToLTy` maps it to None exactly as
-- "" would.
tyHeadName (TyVar n) = n
tyHeadName (TyApp a _) = tyHeadName a
tyHeadName (TyConstrained _ t) = tyHeadName t
tyHeadName (TyEffect _ _ t) = tyHeadName t
tyHeadName (TyNamed _ t _) = tyHeadName t
tyHeadName (TyQual t _ _) = tyHeadName t
tyHeadName _ = ""

-- ── an untyped lowering's rows, from the signatures the source declares ──────
-- An untyped lowering stamps every source binder `RTValue`, so a backend takes its
-- generic path for all of them.  A top-level function whose `DTypeSig` names
-- builtin scalar types has already said what its parameters hold and what it
-- returns; this states that as the rows an elaboration would have published, so
-- the generic path is left to the binders the source does not type.  A
-- parameter or result whose declared head is not a builtin scalar keeps its
-- `RTValue`, and a function whose clauses take a different number of parameters
-- than its signature declares (an eta-reduced definition) is left alone.
export
stampDeclaredSignatures : List Decl -> CProgram -> CProgram
stampDeclaredSignatures decls (prog@(CProgram groups _ _ _ _ facts)) =
  let sigs = declaredScalarSigs decls
  let edits = BM.fromList (flatMap (bindSigEdits sigs) groups)
  withBinderRows (map (applyRowEdit edits) facts.factBinders) prog

-- What a signature changes about one row: the type the binder holds and, for a
-- function, the type it returns.
data RowEdit = RowEdit (Option RuntimeType) (Option RuntimeType)

declaredScalarSigs : List Decl ->
  OrdMap (List (Option RuntimeType), Option RuntimeType)
declaredScalarSigs decls =
  omFromPairs (reverseL (flatMap declaredScalarSig decls)) omEmpty

declaredScalarSig : Decl ->
  List (String, (List (Option RuntimeType), Option RuntimeType))
declaredScalarSig (DTypeSig _ name ty _) = [
  (
    name,
    (
      map (t => scalarHeadType (tyHeadName t)) (methodArgTys ty),
      scalarHeadType (tyHeadName (methodRetTy ty)),
    ),
  ),
]
declaredScalarSig (DAttrib _ inner) = declaredScalarSig inner
declaredScalarSig _ = []

scalarHeadType : String -> Option RuntimeType
scalarHeadType "Int" = Some RTInt
scalarHeadType "Float" = Some RTFloat
scalarHeadType "Bool" = Some RTBool
scalarHeadType "Char" = Some RTChar
scalarHeadType "String" = Some RTString
scalarHeadType "Unit" = Some RTUnit
scalarHeadType "U64" = Some RTU64
scalarHeadType "I64" = Some RTI64
scalarHeadType "U32" = Some RTU32
scalarHeadType "I32" = Some RTI32
scalarHeadType "U16" = Some RTU16
scalarHeadType "U8" = Some RTU8
scalarHeadType _ = None

bindSigEdits : OrdMap (List (Option RuntimeType), Option RuntimeType) ->
  CBind ->
  List (Int, RowEdit)
bindSigEdits sigs (CBind name clauses _ bid) = match omLookup name sigs
  None => []
  Some (ptys, ret) =>
    if allList (clauseTakes (listLen ptys)) clauses then
      (binderOrdinal bid, functionSigEdit ptys ret)
        :: flatMap (clauseParamEdits ptys) clauses
    else
      []

clauseTakes : Int -> CClause -> Bool
clauseTakes n (CClause pats _) = listLen pats == n

-- A value binding holds what its signature declares; a function returns it.
functionSigEdit : List (Option RuntimeType) -> Option RuntimeType -> RowEdit
functionSigEdit [] ret = RowEdit ret ret
functionSigEdit _ ret = RowEdit None ret

clauseParamEdits : List (Option RuntimeType) -> CClause -> List (Int, RowEdit)
clauseParamEdits ptys (CClause pats _) = paramSigEdits ptys pats

paramSigEdits : List (Option RuntimeType) -> List Pat -> List (Int, RowEdit)
paramSigEdits ((Some t) :: tys) ((PVar _ _ bid) :: pats) =
  (binderOrdinal bid, RowEdit (Some t) None) :: paramSigEdits tys pats
paramSigEdits (_ :: tys) (_ :: pats) = paramSigEdits tys pats
paramSigEdits _ _ = []

applyRowEdit : BM.Map Int RowEdit -> BinderRow -> BinderRow
applyRowEdit edits row = match BM.get (binderOrdinal row.brId) edits
  Some (RowEdit ty ret) => BinderRow {
    brId = row.brId,
    brName = row.brName,
    brType = optionOr row.brType ty,
    brReturns = match ret
      Some t => Some t
      None => row.brReturns,
    brSigned = row.brSigned,
  }
  None => row

-- The canonical typed producer lives in `types.typecheck`, but this guard is a
-- property of the FINISHED bare-name-keyed emitter table rather than of one
-- module's typecheck.  Keeping the validator here lets both the typed carrier and
-- the untyped snapshot fallback share the existing one-symbol/one-signature
-- refusal without asking typecheck to import lowering (which would be a cycle).
export
validateFfiExternTypeNames : List (String, (List (String, String), (List String, String))) ->
  List (String, (List (String, String), (List String, String)))
validateFfiExternTypeNames rows =
  -- The guard is over the finished projection so duplicate C symbols are rejected.
  ffiCheckExternRowsDistinct omEmpty (hostRows "c" rows)
  rows

-- One C symbol is one C function, so it has one signature, however many
-- declarations bind it.  The walk reads each row's `c` binding (`hostRows "c"`):
-- a `js` binding names a function in the host's bindings, which the wasm emitter
-- imports once per program-wide name.  The rows are keyed by the extern's program-wide name
-- (`types.private_mangle.externSymbolName`): a declaration with `bind` clauses is
-- module-scoped, so two modules binding one Medaka name to two symbols get two
-- rows; one without them is keyed by its spelling, which is the C symbol it
-- binds.  So every declaration of a symbol has its own row, under its own name or
-- a shared one, and two of them that agree share the C function legitimately and
-- this walk is silent.  Two that DISAGREE would each marshal through its own row
-- into a function only one of the signatures can describe: `useY 4.0` against an
-- `Int -> Int` row printed 139888567046080 at exit 0, and the `Float -> Float`
-- variant segfaulted.  Neither has any channel to reach the author, so the
-- contradiction is refused here rather than emitted.  The key is the symbol, not
-- the row's name: a shared name would also keep only one of two rows
-- (`omFromPairs` in `EmitInputData`), and a shared name implies a shared symbol.
--
-- A PANIC, not a located diagnostic, and that is the stage's own limit rather than
-- a choice: Core IR lowering runs post-typecheck, where [T-ERRORS-ACCUM]'s
-- accumulating pipeline is no longer available, and this is the same shape the
-- existing whole-program injectivity guard in `backend.core_validate` uses
-- (`core_validate.validateImplSymbolInjectivity`) for the same reason.
--
-- The three data lines are UNINDENTED on purpose, matching
-- `core_validate.checkImplSymbolsInjective`: they are CONTENT-derived, so a
-- `stdout-line` pin can match them with `grep -qxF` without false-draining on a
-- rewording of the prose.
ffiCheckExternRowsDistinct : OrdMap (String, String) ->
  List (String, (String, (List String, String))) ->
  Unit
ffiCheckExternRowsDistinct _ [] = ()
ffiCheckExternRowsDistinct seen ((n, (sym, sh)) :: rest) =
  let k = ffiRowShapeKey sh
  match omLookup sym seen
    None => ffiCheckExternRowsDistinct (omInsert sym (n, k) seen) rest
    Some (_, prev) if prev == k => ffiCheckExternRowsDistinct seen rest
    Some (prevName, prev) =>
      panic
        "foreign declaration collision: the C symbol `\{sym}` is declared twice with different signatures.\ncolliding symbol: \{sym}\nMedaka names: \{externNamesApart sym prevName n}\ndeclaration 1: \{prev}\ndeclaration 2: \{k}\nTwo foreign declarations bind ONE C symbol (by name or by a `bind c` clause), so they name ONE C function and only one of these two signatures can describe it. The other declaration's calls would be marshalled through the wrong signature -- a wrong value at exit 0, or a memory fault. Give the two declarations the same signature, or bind the differing one to a differently-named C symbol."

-- The rendered `(argument heads, return head)` row, for the collision message and
-- the comparison behind it.  Same projection the index itself stores, so the guard
-- cannot be stricter or looser than the table it is protecting.
ffiRowShapeKey : (List String, String) -> String
ffiRowShapeKey (args, ret) = "\{joinWith "," args} -> \{ret}"

-- the RESULT type of a (possibly-constrained, possibly-effectful) function type
-- (the `r` of `a -> b -> … -> r`); a non-function type is its own result.
methodRetTy : Ty -> Ty
methodRetTy (TyConstrained _ t) = methodRetTy t
methodRetTy (TyEffect _ _ t) = methodRetTy t
methodRetTy (TyFun _ b) = methodRetTy b
methodRetTy (TyQual t _ _) = methodRetTy t
methodRetTy t = t

-- positions (0-based) whose type is a TyFun whose result mentions a param.
selfFnPositions : Int -> List Ty -> List String -> List Int
selfFnPositions _ [] _ = []
selfFnPositions i (t :: ts) params
  | tyIsFunReturningSelf t params = i :: selfFnPositions (i + 1) ts params
  | otherwise = selfFnPositions (i + 1) ts params

tyIsFunReturningSelf : Ty -> List String -> Bool
tyIsFunReturningSelf (TyFun _ b) params =
  tyMentionsParams (methodResultTy b) params
tyIsFunReturningSelf (TyConstrained _ t) params = tyIsFunReturningSelf t params
tyIsFunReturningSelf (TyEffect _ _ t) params = tyIsFunReturningSelf t params
tyIsFunReturningSelf _ _ = False

funClausesOf : ProgramFacts -> SymbolOrigins -> List Decl -> List OriginClause
funClausesOf facts origins xs0 = go xs0
  where
    go [] = []
    go ((DFunDef _ n pats body site bid) :: rest) =
      originClauses facts origins n site bid (FunClause pats body) ++ go rest
    go ((DLetGroup _ binds) :: rest) =
      letGroupClausesOf facts origins binds ++ go rest
    go ((DAttrib _ d) :: rest) = go (d :: rest)
    go (_ :: rest) = go rest

letGroupClausesOf : ProgramFacts ->
  SymbolOrigins ->
  List LetBind ->
  List OriginClause
letGroupClausesOf facts origins xs0 = go xs0
  where
    go [] = []
    go ((LetBind n clauses site bid) :: rest) =
      flatMap (originClauses facts origins n site bid) clauses ++ go rest

originClauses : ProgramFacts ->
  SymbolOrigins ->
  String ->
  Loc ->
  BinderId ->
  FunClause ->
  List OriginClause
originClauses facts origins n site bid (FunClause pats body) =
  let origin = functionOrigin origins bid n
  map (c => OriginClause origin n c site bid) (lowerClauses facts pats body)

ctorArities : List Decl -> List (String, Int)
ctorArities [] = []
ctorArities ((DData { dataCtors = variants }) :: rest) =
  map variantArity variants ++ ctorArities rest
-- A newtype is structurally a single-constructor, single-field data type, so its
-- constructor is a callable arity-1 ctor (matches the oracle's `make_ctor con 1`).
-- Without this the emitter sees `UserId 42` as an unbound variable.
ctorArities ((DNewtype { newtypeCtor = con }) :: rest) =
  (con, 1) :: ctorArities rest
ctorArities ((DAttrib _ d) :: rest) = ctorArities (d :: rest)
ctorArities (_ :: rest) = ctorArities rest

-- a readable tag for the unsupported-node panic
nodeTag : Expr -> String
nodeTag (ESection _) = "ESection"
nodeTag (EGuards _) = "EGuards"
nodeTag (EDo _ _) = "EDo"
nodeTag (EStringInterp _) = "EStringInterp"
nodeTag (EVariantUpdate _ _ _ _) = "EVariantUpdate"
nodeTag (EMapLit _ _) = "EMapLit"
nodeTag (ESetLit _ _) = "ESetLit"
nodeTag (EAsPat _ _) = "EAsPat"
nodeTag (EOrPat _) = "EOrPat"
nodeTag (EMethodRef _) = "EMethodRef"
nodeTag (EDictApp _) = "EDictApp"
nodeTag _ = "?"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigins" false) (mem "SymbolOrigin" true) (mem "CoreSymbolOrigins" true) (mem "originKey" false) (mem "functionOrigin" false) (mem "singleProgramOrigins" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "lowerExterns" false) (mem "saturateExternCalls" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("ir" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "InlineReach" true) (mem "inlineCallsFor" false))))
(DUse false (UseGroup ("ir" "core_opt_devirt") ((mem "directSoleImpl" false))))
(DUse false (UseGroup ("ir" "core_opt_lift") ((mem "liftLocalFunctions" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "siteGenericInt" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "simplifyProgram" false))))
(DUse false (UseGroup ("ir" "core_opt_static") ((mem "markStaticData" false))))
(DUse false (UseGroup ("ir" "core_opt_static_args") ((mem "specializeStaticArgs" false))))
(DUse false (UseGroup ("ir" "core_opt_wrapper") ((mem "rewrapForwards" false) (mem "splitWrappedFunctions" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "nestLetGroup" false))))
(DUse false (UseGroup ("ir" "occurrence_work") ((mem "OccurrenceWork" false) (mem "isAtomicArg" false) (mem "occurrenceWork" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "planConstructors" false) (mem "withConstructorPlan" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "inlineTrivialCalls" false) (mem "propagateLiteralGlobals" false) (mem "renameCapturingLocals" false))))
(DUse false (UseGroup ("ir" "core_specialize") ((mem "specializeDictionaries" false) (mem "specializeWithReport" false) (mem "defaultSpecializeBudget" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "CorePass" true) (mem "PassConfig" true) (mem "PassRun" true) (mem "PassFault" true) (mem "defaultPassConfig" false) (mem "runPasses" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "declaredRecordFieldOrders" false) (mem "methodLevelConstraints" false) (mem "isWildPat" false) (mem "variantArity" false) (mem "letBindName" false) (mem "noBinderId" false) (mem "BinderId" true) (mem "Lit" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "Pat" true) (mem "RecPatField" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "DoStmt" true) (mem "FieldAssign" true) (mem "LetBind" true) (mem "FunClause" true) (mem "Addr" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "hostRows" false) (mem "Attr" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Field" true) (mem "Ty" true) (mem "Constraint" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "OpPlace" true) (mem "Route" true) (mem "TyConOrigin" true) (mem "ifaceIdentity" false) (mem "guardMissName" false) (mem "defaultReceiverDict" false) (mem "patHasOr" false) (mem "orCandidates" false) (mem "paramCandidates" false) (mem "armCandidates" false) (mem "armHasOr" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false) (mem "evDictRoutesIn" false) (mem "evMethodRoutesIn" false) (mem "evSiteHeadIn" false) (mem "evSiteScalarIn" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "isGivenRooted" false) (mem "ifaceMethodArityKey" false) (mem "ifaceWordOfKey" false) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false) (mem "ImplSym" true) (mem "noImplSym" false) (mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "MethodResultFact" true) (mem "noDeclFacts" false) (mem "CallMode" true) (mem "CallSite" true) (mem "mkApp" false) (mem "leadingDictParams" false) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true) (mem "siteSentinelName" false) (mem "mapProgramBinders" false) (mem "BinderSite" true) (mem "obviousRuntimeType" false) (mem "withBinderRows" false) (mem "LinkedRows" true) (mem "LinkedInstance" true) (mem "LinkedMethod" true) (mem "LinkedTables" true) (mem "noLinkedRows" false) (mem "withLinkedRows" false) (mem "entryValueArity" false) (mem "entryArityKey" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapProg" false) (mem "freshBinderId" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true) (mem "binderOrdinal" false) (mem "binderRowIn" false) (mem "BinderTypeTable" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("frontend" "marker") ((mem "localBoundNames" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false) (mem "InstanceShape" true) (mem "emptyDispositionTable" false) (mem "ifaceSuperCount" false) (mem "inheritorsOf" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false) (mem "buildIfaceDispatch" false) (mem "tyvarsInArgs" false) (mem "headTyconHead" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "exprStartLoc" false) (mem "isNoLoc" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "take" false) (mem "drop" false) (mem "range" false) (mem "sortBy" false) (mem "isSortedBy" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "externNamesApart" false) (mem "injectiveIdent" false) (mem "displayCtorName" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "noneHeadTag" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "reverseL" false) (mem "fallthroughName" false))))
(DTypeSig false "composeVar" (TyCon "String"))
(DFunDef false "composeVar" () (ELit (LString "$cf")))
(DTypeSig false "cmethodOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "CExpr"))))
(DFunDef false "cmethodOf" ((PVar "name") (PTuple (PVar "iface") (PVar "arity") (PVar "route") (PVar "implRoutes") (PVar "methodRoutes"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "route")) (EVar "implRoutes")) (EVar "methodRoutes"))))
(DTypeSig false "lower" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Expr") (TyCon "CExpr"))))
(DFunDef false "lower" (PWild (PCon "ELit" (PCon "LByte" (PVar "n")))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "lower" (PWild (PCon "ELit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "lower" (PWild (PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "lower" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") PWild PWild)) (EApp (EVar "CLit") (EApp (EApp (EVar "LU64") (EVar "hi")) (EVar "lo"))))
(DFunDef false "lower" (PWild (PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))
(DFunDef false "lower" (PWild (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))
(DFunDef false "lower" (PWild (PCon "EVarAt" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "lower" ((PVar "facts") (PAs "app" (PCon "EApp" (PVar "f") (PVar "x")))) (EApp (EApp (EApp (EApp (EVar "lowerApp") (EVar "facts")) (EApp (EVar "exprStartLoc") (EVar "app"))) (EVar "f")) (EListLit (EVar "x"))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELam" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "lowered")) (EApp (EApp (EApp (EVar "orDefaultParams") (EVar "facts")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "params")) (EVar "lowered")))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELet" (PVar "site") (PCon "False") (PVar "pat") (PVar "e1") (PVar "e2"))) (EIf (EApp (EVar "patMayFail") (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EVar "letDecision") (EVar "facts")) (EVar "site")) (EVar "pat")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e1"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e2"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELet" PWild (PVar "recFlag") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recFlag")) (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e1"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e2"))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "nestLetGroup") (EApp (EApp (EVar "map") (EApp (EVar "lowerBind") (EVar "facts"))) (EVar "binds"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "lowerMatch") (EVar "facts")) (EVar "noDeclLoc")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "lower" ((PVar "facts") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "c"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "t"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "lowerBinop") (EVar "facts")) (EVar "op")) (EVar "l")) (EVar "r")) (ELit (LString ""))))
(DFunDef false "lower" ((PVar "facts") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EVar "op")) (EVar "AGlobal"))) (EListLit (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r")))))
(DFunDef false "lower" ((PVar "facts") (PCon "EUnOp" (PLit (LString "!")) (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (ELit (LString "value"))) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))
(DFunDef false "lower" ((PVar "facts") (PCon "EUnOp" (PVar "op") (PVar "e") (PCon "OpPlace" PWild (PVar "ev")))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EApp (EApp (EVar "evSiteScalarIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))) (EVar "noDeclLoc")))
(DFunDef false "lower" ((PVar "facts") (PCon "ETuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EVar "lower") (EVar "facts"))) (EVar "es"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EListLit" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EVar "lower") (EVar "facts"))) (EVar "es"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EVar "lower") (EVar "facts"))) (EVar "es"))))
(DFunDef false "lower" ((PVar "facts") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "lo"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "lower" ((PVar "facts") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "lo"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "lower" (PWild (PCon "EIndex" PWild PWild)) (EApp (EVar "panic") (ELit (LString "EIndex is desugared to index before lowering"))))
(DFunDef false "lower" (PWild (PCon "ESlice" PWild PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "ESlice is desugared to slice before lowering"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EFieldAccess" (PVar "e") (PVar "f") (PVar "ev"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EVar "f")) (EApp (EApp (EVar "evSiteHeadIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))) (EUnOp "-" (ELit (LInt 1)))))
(DFunDef false "lower" ((PVar "facts") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "lowerField") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "lower" ((PVar "facts") (PCon "ERecordUpdate" (PVar "base") (PVar "fields") (PVar "ev"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EApp (EApp (EVar "evSiteHeadIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "lowerField") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EVariantUpdate" (PVar "con") (PVar "org") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EApp (EVar "variantUpdateDecision") (EApp (EVar "exprStartLoc") (EVar "base"))) (EVar "con")) (EVar "org")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "lowerField") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "stmts"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EAnnot" (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild) (PRec "TyCon" ((rf "tyConName" (PVar "tag"))) false))) (EApp (EApp (EApp (EApp (EApp (EVar "lowerBinop") (EVar "facts")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")))
(DFunDef false "lower" ((PVar "facts") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e")))
(DFunDef false "lower" ((PVar "facts") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e")))
(DFunDef false "lower" ((PVar "facts") (PCon "EMethodAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EVar "cmethodOf") (EVar "name")) (EApp (EApp (EVar "evMethodRoutesIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EDictAt" (PVar "name") PWild (PVar "ev"))) (EMatch (EApp (EApp (EVar "evDictRoutesIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev")) (arm (PList) () (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))) (arm (PVar "routes") () (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELoc" (PVar "l") (PCon "EMatch" (PVar "scrut") (PVar "arms")))) (EApp (EApp (EApp (EApp (EVar "lowerMatch") (EVar "facts")) (EVar "l")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "lower" ((PVar "facts") (PCon "ELoc" (PVar "loc") (PCon "EUnOp" (PLit (LString "-")) (PVar "e") (PCon "OpPlace" PWild (PVar "ev"))))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (ELit (LString "-"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EApp (EApp (EVar "evSiteScalarIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))) (EVar "loc")))
(DFunDef false "lower" ((PVar "facts") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e")))
(DFunDef false "lower" ((PVar "facts") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e")))
(DFunDef false "lower" (PWild (PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir lower: unsupported node ")) (EApp (EVar "nodeTag") (EVar "other")))))
(DTypeSig false "lowerApp" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "CExpr"))))))
(DFunDef false "lowerApp" ((PVar "facts") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "args")) (EApp (EApp (EVar "go") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (clause ((PCon "ELoc" PWild (PCon "EApp" (PVar "f") (PVar "x"))) (PVar "args")) (EApp (EApp (EVar "go") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (clause ((PVar "head") (PVar "args")) (EBlock (DoLet false false (PVar "loweredHead") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "head"))) (DoLet false false (PVar "lowered") (EApp (EApp (EVar "map") (EApp (EVar "lower") (EVar "facts"))) (EVar "args"))) (DoLet false false (PVar "site") (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "False")) (EIf (EBinOp "||" (EApp (EVar "isNoLoc") (EVar "loc")) (EApp (EVar "namesItsCaller") (EVar "loweredHead"))) (EVar "noDeclLoc") (EVar "loc")))) (DoExpr (EMatch (EVar "loweredHead") (arm (PCon "CApp" (PVar "f") (PVar "inner") PWild) () (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "inner") (EVar "lowered"))) (EVar "site"))) (arm (PVar "f") () (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "lowered")) (EVar "site"))))))))) (EVar "go")))
(DTypeSig false "namesItsCaller" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "namesItsCaller" ((PCon "CVar" (PLit (LString "stringSliceBytes")) PWild)) (EVar "True"))
(DFunDef false "namesItsCaller" (PWild) (EVar "False"))
(DTypeSig false "lowerBinop" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyCon "CExpr")))))))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString "&&")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r"))) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "False")))))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString "||")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l"))) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "True")))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r"))))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString "|>")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EVar "lower") (EVar "facts")) (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l"))))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString ">>")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EApp (EApp (EVar "composition") (EVar "facts")) (EVar "l")) (EVar "r")) (EVar "composeLam")))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString "<<")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EApp (EApp (EVar "composition") (EVar "facts")) (EVar "l")) (EVar "r")) (ELam ((PVar "g") (PVar "f")) (EApp (EApp (EVar "composeLam") (EVar "f")) (EVar "g")))))
(DFunDef false "lowerBinop" ((PVar "facts") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r"))) (EVar "tag")) (EApp (EVar "exprStartLoc") (EVar "l"))))
(DTypeSig false "composition" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyCon "CExpr"))))))
(DFunDef false "composition" ((PVar "facts") (PVar "l") (PVar "r") (PVar "compose")) (EApp (EApp (EApp (EVar "formedFirst") (ELit (LString "$cl"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l"))) (ELam ((PVar "left")) (EApp (EApp (EApp (EVar "formedFirst") (ELit (LString "$cr"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r"))) (EApp (EVar "compose") (EVar "left"))))))
(DTypeSig false "formedFirst" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "formedFirst" (PWild (PAs "e" (POr (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild))) (PVar "body")) (EApp (EVar "body") (EVar "e")))
(DFunDef false "formedFirst" ((PVar "name") (PVar "e") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "e")) (EApp (EVar "body") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")))))
(DTypeSig false "composeLam" (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "composeLam" ((PVar "first") (PVar "second")) (EApp (EApp (EVar "CLam") (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "composeVar")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))) (EApp (EApp (EVar "mkApp") (EVar "second")) (EListLit (EApp (EApp (EVar "mkApp") (EVar "first")) (EListLit (EApp (EApp (EVar "CVar") (EVar "composeVar")) (EVar "AGlobal"))))))))
(DTypeSig false "lowerArm" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Arm") (TyCon "CArm"))))
(DFunDef false "lowerArm" ((PVar "facts") (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EVar "map") (EApp (EVar "lowerGuard") (EVar "facts"))) (EVar "guards"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))))
(DTypeSig false "lowerGuard" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Guard") (TyCon "CGuard"))))
(DFunDef false "lowerGuard" ((PVar "facts") (PCon "GBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerGuard" ((PVar "facts") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EApp (EVar "eraseBytePat") (EVar "p"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DTypeSig false "lowerMatch" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CExpr"))))))
(DFunDef false "lowerMatch" ((PVar "facts") (PVar "site") (PVar "cscrut") (PVar "rawArms")) (EBlock (DoLet false false (PVar "arms") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "eraseMissPat") (EVar "eraseByteArm"))) (EVar "rawArms"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "lowerMatchErased") (EVar "facts")) (EVar "site")) (EVar "cscrut")) (EVar "arms")))))
(DTypeSig false "lowerMatchErased" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CExpr"))))))
(DFunDef false "lowerMatchErased" ((PVar "facts") (PVar "site") (PVar "cscrut") (PVar "arms")) (EIf (EApp (EApp (EVar "any") (EVar "armOr")) (EVar "arms")) (EBlock (DoLet false false (PVar "carms") (EApp (EApp (EApp (EVar "lowerOrArms") (EVar "facts")) (ELit (LInt 0))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "cscrut")) (EVar "carms")) (EApp (EApp (EVar "compileArmsC") (EApp (EVar "NoArm") (EVar "site"))) (EVar "carms"))))) (EIf (EApp (EApp (EVar "allList") (EVar "armTreeable")) (EVar "arms")) (EApp (EApp (EApp (EVar "CDecision") (EVar "cscrut")) (EApp (EApp (EVar "map") (EApp (EVar "lowerArm") (EVar "facts"))) (EVar "arms"))) (EApp (EApp (EVar "compileArms") (EApp (EVar "NoArm") (EVar "site"))) (EVar "arms"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "CMatch") (EVar "cscrut")) (EApp (EApp (EVar "map") (EApp (EVar "lowerArm") (EVar "facts"))) (EVar "arms"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "letDecision" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "letDecision" ((PVar "facts") (PVar "site") (PVar "rawPat") (PVar "scrut") (PVar "body")) (EBlock (DoLet false false (PVar "pat") (EApp (EVar "eraseBytePat") (EVar "rawPat"))) (DoLet false false (PVar "arms") (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EListLit)))) (EApp (EVar "orCandidates") (EVar "pat")))) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EApp (EVar "LetRefuted") (EVar "site"))) (EVar "arms"))))))
(DTypeSig false "variantUpdateDecision" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr")))))))
(DFunDef false "variantUpdateDecision" ((PVar "site") (PVar "con") (PVar "org") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "temp") (EApp (EApp (EVar "CVar") (EVar "variantBaseTemp")) (EVar "AGlobal"))) (DoLet false false (PVar "arms") (EListLit (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "con")) (EVar "org")) (EListLit)) (EVar "False"))) (EListLit)) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "temp")) (EVar "fields"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "variantBaseTemp")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "base")) (EApp (EApp (EApp (EVar "CDecision") (EVar "temp")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EApp (EApp (EVar "VariantMiss") (EVar "site")) (EApp (EVar "displayCtorName") (EVar "con")))) (EVar "arms")))))))
(DTypeSig false "variantBaseTemp" (TyCon "String"))
(DFunDef false "variantBaseTemp" () (ELit (LString "$vu$base")))
(DTypeSig false "armOr" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armOr" ((PCon "Arm" (PVar "pat") (PVar "guards") PWild)) (EApp (EApp (EVar "armHasOr") (EVar "pat")) (EVar "guards")))
(DTypeSig false "lowerOrArms" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyCon "CArm"))))))
(DFunDef false "lowerOrArms" (PWild PWild (PList)) (EListLit))
(DFunDef false "lowerOrArms" ((PVar "facts") (PVar "n") (PCons (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "cands") (EApp (EApp (EVar "armCandidates") (EVar "pat")) (EVar "guards"))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (EVar "n")) (EVar "cands")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))) (EApp (EApp (EApp (EVar "lowerOrArms") (EVar "facts")) (EBinOp "+" (EVar "n") (EApp (EVar "listLen") (EVar "cands")))) (EVar "rest"))))))
(DTypeSig false "candidateArms" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Guard")))) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CArm")))))))
(DFunDef false "candidateArms" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "candidateArms" ((PVar "facts") (PVar "n") (PCons (PTuple (PVar "p") (PVar "gs")) (PVar "more")) (PVar "body")) (EBinOp "::" (EApp (EApp (EApp (EVar "CArm") (EVar "p")) (EApp (EApp (EVar "map") (EApp (EVar "lowerGuard") (EVar "facts"))) (EVar "gs"))) (EVar "body")) (EApp (EApp (EVar "map") (ELam ((PVar "cand")) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EVar "fst") (EVar "cand"))) (EApp (EApp (EVar "map") (EApp (EVar "lowerGuard") (EVar "facts"))) (EApp (EVar "snd") (EVar "cand")))) (EVar "n")))) (EVar "more"))))
(DTypeSig false "orParams" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr") (TyCon "Pat"))))
(DFunDef false "orParams" ((PVar "pats")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "orParamNames") (ELit (LInt 0))) (EVar "pats"))) (DoLet false false (PVar "params") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "named"))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "named")) (arm (PList (PTuple (PVar "v") (PVar "p"))) () (ETuple (EVar "params") (EApp (EApp (EVar "CVar") (EVar "v")) (EVar "AGlobal")) (EVar "p"))) (arm (PVar "tested") () (ETuple (EVar "params") (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "CVar") (EApp (EVar "fst") (EVar "t"))) (EVar "AGlobal")))) (EVar "tested"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "tested")))))))))
(DTypeSig false "orParamNames" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Pat"))))))))
(DFunDef false "orParamNames" (PWild (PList)) (EListLit))
(DFunDef false "orParamNames" ((PVar "i") (PCons (PVar "p") (PVar "rest"))) (EIf (EApp (EVar "patHasOr") (EVar "p")) (EBlock (DoLet false false (PVar "v") (EBinOp "++" (ELit (LString "$or")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "PVar") (EVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EListLit (ETuple (EVar "v") (EVar "p")))) (EApp (EApp (EVar "orParamNames") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "p") (EListLit)) (EApp (EApp (EVar "orParamNames") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "orDecision" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "FailSite") (TyFun (TyCon "CExpr") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr"))))))))
(DFunDef false "orDecision" ((PVar "facts") (PVar "site") (PVar "scrut") (PVar "pat") (PVar "body") (PVar "tail")) (EBlock (DoLet false false (PVar "cands") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EListLit)))) (EApp (EVar "orCandidates") (EVar "pat")))) (DoLet false false (PVar "arms") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (ELit (LInt 0))) (EVar "cands")) (EVar "body")) (EVar "tail"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EVar "site")) (EVar "arms"))))))
(DTypeSig false "lowerOrClause" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))))
(DFunDef false "lowerOrClause" ((PVar "facts") (PVar "rawPats") (PVar "body")) (EApp (EApp (EApp (EVar "lowerErasedClause") (EVar "facts")) (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "rawPats"))) (EVar "body")))
(DTypeSig false "lowerErasedClause" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))))
(DFunDef false "lowerErasedClause" ((PVar "facts") (PVar "pats") (PVar "body")) (EIf (EApp (EApp (EVar "any") (EVar "patHasOr")) (EVar "pats")) (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))) (DoExpr (EIf (EApp (EVar "cFallsThrough") (EVar "lowered")) (EApp (EApp (EVar "map") (ELam ((PVar "ps")) (ETuple (EVar "ps") (EVar "lowered")))) (EApp (EVar "paramCandidates") (EVar "pats"))) (EBlock (DoLet false false (PVar "miss") (EApp (EApp (EApp (EVar "CArm") (EVar "PWild")) (EListLit)) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EVar "fallthroughName")) (EVar "AGlobal"))) (EListLit (EApp (EVar "CLit") (EVar "LUnit")))))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "orTested") (EVar "facts")) (EVar "pats")) (EVar "lowered")) (EListLit (EVar "miss"))))))))) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "pats") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cFallsThrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "cFallsThrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "cFallsThrough" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "f")) (EApp (EApp (EVar "any") (EVar "cFallsThrough")) (EVar "args"))))
(DFunDef false "cFallsThrough" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "c")) (EApp (EVar "cFallsThrough") (EVar "t"))) (EApp (EVar "cFallsThrough") (EVar "f"))))
(DFunDef false "cFallsThrough" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "e1")) (EApp (EVar "cFallsThrough") (EVar "e2"))))
(DFunDef false "cFallsThrough" ((PCon "CLetGroup" PWild (PVar "b"))) (EApp (EVar "cFallsThrough") (EVar "b")))
(DFunDef false "cFallsThrough" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EVar "stmtFallsThrough")) (EVar "stmts")))
(DFunDef false "cFallsThrough" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "scrut")) (EApp (EApp (EVar "any") (EVar "armFallsThrough")) (EVar "arms"))))
(DFunDef false "cFallsThrough" ((PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "scrut")) (EApp (EApp (EVar "any") (EVar "armFallsThrough")) (EVar "arms"))))
(DFunDef false "cFallsThrough" ((POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild) (PCon "CStatic" PWild))) (EVar "False"))
(DTypeSig false "stmtFallsThrough" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtFallsThrough" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DFunDef false "stmtFallsThrough" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DFunDef false "stmtFallsThrough" ((PCon "CSAssign" PWild (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DTypeSig false "armFallsThrough" (TyFun (TyCon "CArm") (TyCon "Bool")))
(DFunDef false "armFallsThrough" ((PCon "CArm" PWild (PVar "gs") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "any") (EVar "guardFallsThrough")) (EVar "gs")) (EApp (EVar "cFallsThrough") (EVar "b"))))
(DFunDef false "armFallsThrough" ((PCon "CArmAlt" PWild (PVar "gs") PWild)) (EApp (EApp (EVar "any") (EVar "guardFallsThrough")) (EVar "gs")))
(DTypeSig false "guardFallsThrough" (TyFun (TyCon "CGuard") (TyCon "Bool")))
(DFunDef false "guardFallsThrough" ((PCon "CGBool" (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DFunDef false "guardFallsThrough" ((PCon "CGBind" PWild (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DTypeSig false "patMayFail" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patMayFail" ((PCon "PWild")) (EVar "False"))
(DFunDef false "patMayFail" ((PCon "PVar" PWild PWild PWild)) (EVar "False"))
(DFunDef false "patMayFail" ((PCon "PLit" (PCon "LUnit"))) (EVar "False"))
(DFunDef false "patMayFail" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patMayFail") (EVar "p")))
(DFunDef false "patMayFail" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patMayFail")) (EVar "ps")))
(DFunDef false "patMayFail" ((POr (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild))) (EVar "True"))
(DTypeSig false "lowerStmts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "lowerStmts" (PWild (PList)) (EListLit))
(DFunDef false "lowerStmts" ((PVar "facts") (PCons (PCon "DoLet" PWild (PCon "False") (PVar "pat") (PVar "e") (PVar "site")) (PVar "rest"))) (EIf (EApp (EVar "patMayFail") (EVar "pat")) (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EApp (EApp (EApp (EVar "letDecision") (EVar "facts")) (EVar "site")) (EVar "pat")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lowerStmts" ((PVar "facts") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "lowerStmt") (EVar "facts")) (EVar "s")) (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "rest"))))
(DTypeSig false "armTreeable" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armTreeable" ((PCon "Arm" (PVar "pat") PWild PWild)) (EApp (EVar "treeablePat") (EVar "pat")))
(DTypeSig false "treeablePat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "treeablePat" ((PCon "PWild")) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PLit" PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "args")))
(DFunDef false "treeablePat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "&&" (EApp (EVar "treeablePat") (EVar "h")) (EApp (EVar "treeablePat") (EVar "t"))))
(DFunDef false "treeablePat" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "treeablePat") (EVar "p")))
(DFunDef false "treeablePat" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PAnn" PWild PWild)) (EVar "False"))
(DTypeSig false "compileArms" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CTree"))))
(DFunDef false "compileArms" ((PVar "site") (PVar "arms")) (EApp (EApp (EApp (EVar "compileTree") (EVar "site")) (EApp (EApp (EVar "map") (EVar "armHasGuard")) (EVar "arms"))) (EApp (EApp (EVar "initialRows") (EVar "arms")) (ELit (LInt 0)))))
(DTypeSig false "armHasGuard" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armHasGuard" ((PCon "Arm" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DTypeSig true "patNeedsGuard" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patNeedsGuard" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "args")))
(DFunDef false "patNeedsGuard" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EVar "patNeedsGuard") (EVar "h")) (EApp (EVar "patNeedsGuard") (EVar "t"))))
(DFunDef false "patNeedsGuard" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "ps")))
(DFunDef false "patNeedsGuard" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "ps")))
(DFunDef false "patNeedsGuard" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patNeedsGuard") (EVar "p")))
(DFunDef false "patNeedsGuard" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PAnn" PWild PWild))) (EVar "False"))
(DTypeSig false "initialRows" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "initialRows" ((PList) PWild) (EListLit))
(DFunDef false "initialRows" ((PCons (PCon "Arm" (PVar "pat") PWild PWild) (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (EListLit (EApp (EVar "canonPat") (EVar "pat"))) (EVar "i")) (EApp (EApp (EVar "initialRows") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig true "compileTree" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "compileTree" ((PVar "site") (PVar "guards") (PVar "rows")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EApp (EApp (EVar "compileTreeG") (EApp (EApp (EApp (EVar "guardSet") (ELit (LInt 0))) (EVar "guards")) (EVar "omEmpty"))) (EVar "rows"))))
(DTypeSig false "withFailSite" (TyFun (TyCon "FailSite") (TyFun (TyCon "CTree") (TyCon "CTree"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTFail" PWild)) (EApp (EVar "CTFail") (EVar "site")))
(DFunDef false "withFailSite" (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EVar "CTLeaf") (EVar "i")))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTGuard" (PVar "i") (PVar "t"))) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTSwitch" (PVar "bs") (PVar "d"))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EVar "map") (EApp (EVar "failSiteBranch") (EVar "site"))) (EVar "bs"))) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "d"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTDrop" (PVar "t"))) (EApp (EVar "CTDrop") (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DTypeSig false "failSiteBranch" (TyFun (TyCon "FailSite") (TyFun (TyCon "CTBranch") (TyCon "CTBranch"))))
(DFunDef false "failSiteBranch" ((PVar "site") (PCon "CTBranch" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "CTBranch") (EVar "h")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DTypeSig false "treeFailSite" (TyFun (TyCon "CTree") (TyCon "FailSite")))
(DFunDef false "treeFailSite" ((PVar "t")) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EApp (EVar "NoArm") (EVar "noDeclLoc")))))
(DTypeSig false "treeFailSiteOpt" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "FailSite"))))
(DFunDef false "treeFailSiteOpt" ((PCon "CTFail" (PVar "s"))) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "treeFailSiteOpt" ((PCon "CTLeaf" PWild)) (EVar "None"))
(DFunDef false "treeFailSiteOpt" ((PCon "CTGuard" PWild (PVar "t"))) (EApp (EVar "treeFailSiteOpt") (EVar "t")))
(DFunDef false "treeFailSiteOpt" ((PCon "CTSwitch" (PVar "bs") (PVar "d"))) (EMatch (EApp (EVar "firstBranchFailSite") (EVar "bs")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EApp (EVar "treeFailSiteOpt") (EVar "d")))))
(DFunDef false "treeFailSiteOpt" ((PCon "CTDrop" (PVar "t"))) (EApp (EVar "treeFailSiteOpt") (EVar "t")))
(DTypeSig false "firstBranchFailSite" (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "Option") (TyCon "FailSite"))))
(DFunDef false "firstBranchFailSite" ((PList)) (EVar "None"))
(DFunDef false "firstBranchFailSite" ((PCons (PCon "CTBranch" PWild (PVar "t")) (PVar "rest"))) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EApp (EVar "firstBranchFailSite") (EVar "rest")))))
(DTypeSig false "guardSet" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "guardSet" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "guardSet" ((PVar "i") (PCons (PCon "True") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardSet") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "guardSet" ((PVar "i") (PCons (PCon "False") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardSet") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc")))
(DTypeSig false "compileTreeG" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))
(DFunDef false "compileTreeG" (PWild (PList)) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc"))))
(DFunDef false "compileTreeG" ((PVar "guards") (PCons (PVar "row") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "compileRows") (EVar "guards")) (EVar "row")) (EVar "rest")) (EBinOp "::" (EVar "row") (EVar "rest"))))
(DTypeSig false "compileRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))))
(DFunDef false "compileRows" ((PVar "guards") (PTuple (PVar "pats") (PVar "i")) (PVar "rest") (PVar "rows")) (EIf (EApp (EVar "allWild") (EVar "pats")) (EApp (EApp (EApp (EVar "leafOrGuard") (EVar "guards")) (EVar "i")) (EVar "rest")) (EIf (EApp (EApp (EVar "anyList") (EVar "rowHasCon")) (EVar "rows")) (EApp (EApp (EVar "buildConSwitch") (EVar "guards")) (EVar "rows")) (EIf (EApp (EApp (EVar "anyList") (EVar "rowHasLit")) (EVar "rows")) (EApp (EApp (EVar "buildLitSwitch") (EVar "guards")) (EVar "rows")) (EIf (EVar "otherwise") (EApp (EVar "CTDrop") (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EApp (EVar "map") (EVar "dropHead")) (EVar "rows")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "leafOrGuard" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "leafOrGuard" ((PVar "guards") (PVar "i") (PVar "rest")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "guards")) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "CTLeaf") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildConSwitch" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))
(DFunDef false "buildConSwitch" ((PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EVar "conBuckets") (ELit (LInt 0))) (EVar "rows")) (EVar "omEmpty"))) (DoLet false false (PVar "wilds") (EApp (EApp (EVar "wildTailRows") (ELit (LInt 0))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "conBranch") (EVar "guards")) (EVar "buckets")) (EVar "wilds"))) (EApp (EVar "distinctConHeads") (EVar "rows")))) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EVar "defaultMatrix") (EVar "rows")))))))
(DTypeSig false "conBranch" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "CTBranch"))))))
(DFunDef false "conBranch" ((PVar "guards") (PVar "buckets") (PVar "wilds") (PTuple (PVar "c") (PVar "a"))) (EApp (EApp (EVar "CTBranch") (EApp (EApp (EVar "decodeHead") (EVar "c")) (EVar "a"))) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EApp (EVar "mergeByOrd") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketRows") (EVar "c")) (EVar "buckets")))) (EApp (EApp (EVar "map") (EApp (EVar "padWildRow") (EVar "a"))) (EVar "wilds"))))))
(DTypeSig false "buildLitSwitch" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))
(DFunDef false "buildLitSwitch" ((PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EVar "litBuckets") (ELit (LInt 0))) (EVar "rows")) (EVar "omEmpty"))) (DoLet false false (PVar "wilds") (EApp (EApp (EVar "wildTailRows") (ELit (LInt 0))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "litBranch") (EVar "guards")) (EVar "buckets")) (EVar "wilds"))) (EApp (EVar "distinctLits") (EVar "rows")))) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EVar "defaultMatrix") (EVar "rows")))))))
(DTypeSig false "litBranch" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyCon "Lit") (TyCon "CTBranch"))))))
(DFunDef false "litBranch" ((PVar "guards") (PVar "buckets") (PVar "wilds") (PVar "l")) (EApp (EApp (EVar "CTBranch") (EApp (EVar "HLit") (EVar "l"))) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EApp (EVar "mergeByOrd") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketRows") (EApp (EVar "litKey") (EVar "l"))) (EVar "buckets")))) (EVar "wilds")))))
(DTypeSig false "decodeHead" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "CHead"))))
(DFunDef false "decodeHead" ((PLit (LString "__cons__")) PWild) (EVar "HCons"))
(DFunDef false "decodeHead" ((PLit (LString "__nil__")) PWild) (EVar "HNil"))
(DFunDef false "decodeHead" ((PLit (LString "__unit__")) PWild) (EVar "HUnit"))
(DFunDef false "decodeHead" ((PLit (LString "__tuple__")) (PVar "a")) (EApp (EVar "HTuple") (EVar "a")))
(DFunDef false "decodeHead" ((PVar "c") (PVar "a")) (EApp (EApp (EVar "HCon") (EVar "c")) (EVar "a")))
(DTypeSig false "tupleName" (TyCon "String"))
(DFunDef false "tupleName" () (ELit (LString "__tuple__")))
(DTypeSig false "consName" (TyCon "String"))
(DFunDef false "consName" () (ELit (LString "__cons__")))
(DTypeSig false "nilName" (TyCon "String"))
(DFunDef false "nilName" () (ELit (LString "__nil__")))
(DTypeSig false "unitName" (TyCon "String"))
(DFunDef false "unitName" () (ELit (LString "__unit__")))
(DTypeSig false "eraseBytePat" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "eraseBytePat" ((PCon "PLit" (PCon "LByte" (PVar "n")))) (EApp (EVar "PLit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "eraseBytePat" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EVar "eraseBytePat") (EVar "h"))) (EApp (EVar "eraseBytePat") (EVar "t"))))
(DFunDef false "eraseBytePat" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EVar "eraseBytePat") (EVar "p"))))
(DFunDef false "eraseBytePat" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EApp (EVar "eraseByteLit") (EVar "lo"))) (EApp (EVar "eraseByteLit") (EVar "hi"))) (EVar "incl")))
(DFunDef false "eraseBytePat" ((PCon "PRec" (PVar "n") (PVar "org") (PVar "fs") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "eraseBytePatField")) (EVar "fs"))) (EVar "open")))
(DFunDef false "eraseBytePat" ((PAs "p" (POr (PCon "PLit" PWild) (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PAnn" PWild PWild)))) (EVar "p"))
(DTypeSig false "eraseBytePatField" (TyFun (TyCon "RecPatField") (TyCon "RecPatField")))
(DFunDef false "eraseBytePatField" ((PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PVar "sub"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "sub"))))
(DTypeSig false "eraseByteLit" (TyFun (TyCon "Lit") (TyCon "Lit")))
(DFunDef false "eraseByteLit" ((PCon "LByte" (PVar "n"))) (EApp (EVar "LInt") (EVar "n")))
(DFunDef false "eraseByteLit" ((PVar "l")) (EVar "l"))
(DTypeSig false "eraseMissPat" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseMissPat" ((PAs "arm" (PCon "Arm" (PCon "PVar" (PVar "name") PWild PWild) (PVar "guards") (PVar "body")))) (EIf (EBinOp "==" (EVar "name") (EVar "guardMissName")) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EVar "guards")) (EVar "body")) (EVar "arm")))
(DFunDef false "eraseMissPat" ((PVar "arm")) (EVar "arm"))
(DTypeSig false "eraseByteArm" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseByteArm" ((PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EVar "map") (EVar "eraseByteGuard")) (EVar "guards"))) (EVar "body")))
(DTypeSig false "eraseByteGuard" (TyFun (TyCon "Guard") (TyCon "Guard")))
(DFunDef false "eraseByteGuard" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "GBind") (EApp (EVar "eraseBytePat") (EVar "p"))) (EVar "e")))
(DFunDef false "eraseByteGuard" ((PVar "g")) (EVar "g"))
(DTypeSig true "canonPat" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "canonPat" ((PCon "PVar" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PWild")) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LBool" (PCon "True")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "True"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LBool" (PCon "False")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "False"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LUnit"))) (EApp (EApp (EApp (EVar "PCon") (EVar "unitName")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "canonPat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "tupleName")) (EVar "OriginBuiltin")) (EApp (EApp (EVar "map") (EVar "canonPat")) (EVar "ps"))))
(DFunDef false "canonPat" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EVar "canonPat")) (EVar "args"))))
(DFunDef false "canonPat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "PCon") (EVar "consName")) (EVar "OriginBuiltin")) (EListLit (EApp (EVar "canonPat") (EVar "h")) (EApp (EVar "canonPat") (EVar "t")))))
(DFunDef false "canonPat" ((PCon "PList" (PList))) (EApp (EApp (EApp (EVar "PCon") (EVar "nilName")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PList" (PCons (PVar "h") (PVar "r")))) (EApp (EApp (EApp (EVar "PCon") (EVar "consName")) (EVar "OriginBuiltin")) (EListLit (EApp (EVar "canonPat") (EVar "h")) (EApp (EVar "canonPat") (EApp (EVar "PList") (EVar "r"))))))
(DFunDef false "canonPat" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "canonPat") (EVar "p")))
(DFunDef false "canonPat" ((PCon "PRng" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "POr" PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "canonPat") (EVar "p")))
(DTypeSig false "allWild" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "allWild" ((PVar "ps")) (EApp (EApp (EVar "allList") (EVar "isWildPat")) (EVar "ps")))
(DTypeSig false "rowHasCon" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "rowHasCon" ((PTuple (PCons (PCon "PCon" PWild PWild PWild) PWild) PWild)) (EVar "True"))
(DFunDef false "rowHasCon" (PWild) (EVar "False"))
(DTypeSig false "rowHasLit" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "rowHasLit" ((PTuple (PCons (PCon "PLit" PWild) PWild) PWild)) (EVar "True"))
(DFunDef false "rowHasLit" (PWild) (EVar "False"))
(DTypeSig false "dropHead" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))
(DFunDef false "dropHead" ((PTuple (PCons PWild (PVar "ps")) (PVar "i"))) (ETuple (EVar "ps") (EVar "i")))
(DFunDef false "dropHead" ((PTuple (PList) (PVar "i"))) (ETuple (EListLit) (EVar "i")))
(DTypeSig false "distinctConHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "distinctConHeads" ((PVar "rows")) (EApp (EApp (EVar "dedupHeads") (EApp (EVar "colHeads") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "colHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "colHeads" ((PList)) (EListLit))
(DFunDef false "colHeads" ((PCons (PTuple (PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) PWild) PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "c") (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "colHeads") (EVar "rest"))))
(DFunDef false "colHeads" ((PCons PWild (PVar "rest"))) (EApp (EVar "colHeads") (EVar "rest")))
(DTypeSig false "dedupHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "dedupHeads" ((PList) PWild) (EListLit))
(DFunDef false "dedupHeads" ((PCons (PTuple (PVar "c") (PVar "a")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen")) (EApp (EApp (EVar "dedupHeads") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "c") (EVar "a")) (EApp (EApp (EVar "dedupHeads") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "distinctLits" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Lit"))))
(DFunDef false "distinctLits" ((PVar "rows")) (EApp (EApp (EVar "dedupLits") (EApp (EVar "colLits") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "colLits" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Lit"))))
(DFunDef false "colLits" ((PList)) (EListLit))
(DFunDef false "colLits" ((PCons (PTuple (PCons (PCon "PLit" (PVar "l")) PWild) PWild) (PVar "rest"))) (EBinOp "::" (EVar "l") (EApp (EVar "colLits") (EVar "rest"))))
(DFunDef false "colLits" ((PCons PWild (PVar "rest"))) (EApp (EVar "colLits") (EVar "rest")))
(DTypeSig false "dedupLits" (TyFun (TyApp (TyCon "List") (TyCon "Lit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "Lit")))))
(DFunDef false "dedupLits" ((PList) PWild) (EListLit))
(DFunDef false "dedupLits" ((PCons (PVar "l") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "litKey") (EVar "l"))) (DoExpr (EMatch (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (arm (PCon "True") () (EApp (EApp (EVar "dedupLits") (EVar "rest")) (EVar "seen"))) (arm (PCon "False") () (EBinOp "::" (EVar "l") (EApp (EApp (EVar "dedupLits") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen")))))))))
(DTypeSig false "litKey" (TyFun (TyCon "Lit") (TyCon "String")))
(DFunDef false "litKey" ((PCon "LInt" (PVar "n"))) (EBinOp "++" (ELit (LString "i")) (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "litKey" ((PCon "LChar" (PVar "c"))) (EBinOp "++" (ELit (LString "c")) (EVar "c")))
(DFunDef false "litKey" ((PCon "LByte" (PVar "n"))) (EBinOp "++" (ELit (LString "y")) (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "litKey" ((PCon "LString" (PVar "s"))) (EBinOp "++" (ELit (LString "s")) (EVar "s")))
(DFunDef false "litKey" ((PCon "LFloat" (PVar "f"))) (EBinOp "++" (ELit (LString "f")) (EApp (EVar "floatToString") (EApp (EVar "normLitZero") (EVar "f")))))
(DFunDef false "litKey" ((PCon "LBool" (PCon "True"))) (ELit (LString "bT")))
(DFunDef false "litKey" ((PCon "LBool" (PCon "False"))) (ELit (LString "bF")))
(DFunDef false "litKey" ((PCon "LUnit")) (ELit (LString "u")))
(DFunDef false "litKey" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DTypeSig false "normLitZero" (TyFun (TyCon "Float") (TyCon "Float")))
(DFunDef false "normLitZero" ((PVar "f")) (EIf (EBinOp "==" (EVar "f") (ELit (LFloat 0.0))) (ELit (LFloat 0.0)) (EVar "f")))
(DTypeSig false "filterMapRows" (TyFun (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "filterMapRows" (PWild (PList)) (EListLit))
(DFunDef false "filterMapRows" ((PVar "f") (PCons (PVar "r") (PVar "rest"))) (EMatch (EApp (EVar "f") (EVar "r")) (arm (PCon "Some" (PVar "r2")) () (EBinOp "::" (EVar "r2") (EApp (EApp (EVar "filterMapRows") (EVar "f")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "filterMapRows") (EVar "f")) (EVar "rest")))))
(DTypeSig false "bucketRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))
(DFunDef false "bucketRows" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))
(DTypeSig false "pushBucket" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "pushBucket" ((PVar "k") (PVar "r") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "bucketRows") (EVar "k")) (EVar "m")))) (EVar "m")))
(DTypeSig false "conBuckets" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "conBuckets" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "conBuckets" ((PVar "k") (PCons (PTuple (PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "rest")) (PVar "i")) (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "conBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EApp (EApp (EApp (EVar "pushBucket") (EVar "c")) (ETuple (EVar "k") (ETuple (EBinOp "++" (EVar "args") (EVar "rest")) (EVar "i")))) (EVar "acc"))))
(DFunDef false "conBuckets" ((PVar "k") (PCons PWild (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "conBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EVar "acc")))
(DTypeSig false "litBuckets" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "litBuckets" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "litBuckets" ((PVar "k") (PCons (PTuple (PCons (PCon "PLit" (PVar "l")) (PVar "rest")) (PVar "i")) (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "litBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EApp (EApp (EApp (EVar "pushBucket") (EApp (EVar "litKey") (EVar "l"))) (ETuple (EVar "k") (ETuple (EVar "rest") (EVar "i")))) (EVar "acc"))))
(DFunDef false "litBuckets" ((PVar "k") (PCons PWild (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "litBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EVar "acc")))
(DTypeSig false "wildTailRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))
(DFunDef false "wildTailRows" (PWild (PList)) (EListLit))
(DFunDef false "wildTailRows" ((PVar "k") (PCons (PTuple (PCons (PCon "PWild") (PVar "rest")) (PVar "i")) (PVar "more"))) (EBinOp "::" (ETuple (EVar "k") (ETuple (EVar "rest") (EVar "i"))) (EApp (EApp (EVar "wildTailRows") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more"))))
(DFunDef false "wildTailRows" ((PVar "k") (PCons PWild (PVar "more"))) (EApp (EApp (EVar "wildTailRows") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")))
(DTypeSig false "padWildRow" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "padWildRow" ((PVar "arity") (PTuple (PVar "k") (PTuple (PVar "ps") (PVar "i")))) (ETuple (EVar "k") (ETuple (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")) (EVar "ps")) (EVar "i"))))
(DTypeSig false "mergeByOrd" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "mergeByOrd" ((PList) (PVar "ys")) (EApp (EApp (EVar "map") (EVar "untagRow")) (EVar "ys")))
(DFunDef false "mergeByOrd" ((PVar "xs") (PList)) (EApp (EApp (EVar "map") (EVar "untagRow")) (EVar "xs")))
(DFunDef false "mergeByOrd" ((PCons (PTuple (PVar "ka") (PVar "ra")) (PVar "xs")) (PCons (PTuple (PVar "kb") (PVar "rb")) (PVar "ys"))) (EIf (EBinOp "<" (EVar "ka") (EVar "kb")) (EBinOp "::" (EVar "ra") (EApp (EApp (EVar "mergeByOrd") (EVar "xs")) (EBinOp "::" (ETuple (EVar "kb") (EVar "rb")) (EVar "ys")))) (EBinOp "::" (EVar "rb") (EApp (EApp (EVar "mergeByOrd") (EBinOp "::" (ETuple (EVar "ka") (EVar "ra")) (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "untagRow" (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))
(DFunDef false "untagRow" ((PTuple PWild (PVar "r"))) (EVar "r"))
(DTypeSig false "defaultMatrix" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))
(DFunDef false "defaultMatrix" ((PVar "rows")) (EApp (EApp (EVar "filterMapRows") (EVar "defRow")) (EVar "rows")))
(DTypeSig false "defRow" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))
(DFunDef false "defRow" ((PTuple (PCons (PCon "PWild") (PVar "rest")) (PVar "i"))) (EApp (EVar "Some") (ETuple (EVar "rest") (EVar "i"))))
(DFunDef false "defRow" (PWild) (EVar "None"))
(DTypeSig false "lowerField" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "FieldAssign") (TyCon "CField"))))
(DFunDef false "lowerField" ((PVar "facts") (PCon "FieldAssign" (PVar "k") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DTypeSig false "lowerBind" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "LetBind") (TyCon "CBind"))))
(DFunDef false "lowerBind" ((PVar "facts") (PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "flatMap") (EApp (EVar "lowerClause") (EVar "facts"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "lowerClause" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "CClause")))))
(DFunDef false "lowerClause" ((PVar "facts") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "lowerClauses") (EVar "facts")) (EVar "pats")) (EVar "body")))
(DTypeSig false "lowerClauses" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "CClause"))))))
(DFunDef false "lowerClauses" ((PVar "facts") (PVar "pats") (PVar "body")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "CClause") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))))) (EApp (EApp (EApp (EVar "lowerOrClause") (EVar "facts")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "lowerStmt" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "DoStmt") (TyCon "CStmt"))))
(DFunDef false "lowerStmt" ((PVar "facts") (PCon "DoExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerStmt" ((PVar "facts") (PCon "DoLet" PWild (PVar "recFlag") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "CSLet") (EVar "recFlag")) (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerStmt" ((PVar "facts") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerStmt" (PWild PWild) (EApp (EVar "panic") (ELit (LString "core_ir lower: unsupported block statement"))))
(DTypeSig true "lowerProgramWithFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))
(DFunDef false "lowerProgramWithFacts" ((PVar "facts") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EVar "lowerProgramWithFactsConfigured") (EVar "defaultPassConfig")) (EVar "facts")) (EVar "prog"))))
(DTypeSig true "lowerProgramWithFactsConfigured" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun")))))
(DFunDef false "lowerProgramWithFactsConfigured" ((PVar "config") (PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "prog")) (fa "pcLowering" (EVar "UntypedLowering")) (fa "pcFieldOrders" (EListLit)) (fa "pcNoInline" (EListLit)) (fa "pcWholeProgram" (EVar "False")) (fa "pcInterpreted" (EVar "False")) (fa "pcJitted" (EVar "False")) (fa "pcClosedRoots" (EVar "None")) (fa "pcLinked" (EVar "noLinkedRows")) (fa "pcEntries" (EListLit))))) (EVar "interpPasses")) (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EVar "None")) (EListLit)) (EVar "noLinkedRows")) (EVar "prog"))))
(DTypeSig true "lowerTypedProgramWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))
(DFunDef false "lowerTypedProgramWith" ((PVar "facts") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EVar "lowerTypedProgramConfigured") (EVar "defaultPassConfig")) (EVar "facts")) (EVar "prog"))))
(DTypeSig true "lowerTypedProgramConfigured" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun")))))
(DFunDef false "lowerTypedProgramConfigured" ((PVar "config") (PVar "facts") (PVar "prog")) (EBlock (DoLet false false (PVar "dispositions") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "disposition table: no elaboration has published one"))) (EFieldAccess (EVar "facts") "pfDispositions"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "prog")) (fa "pcLowering" (EVar "TypedLowering")) (fa "pcFieldOrders" (EListLit)) (fa "pcNoInline" (EListLit)) (fa "pcWholeProgram" (EVar "False")) (fa "pcInterpreted" (EVar "False")) (fa "pcJitted" (EVar "False")) (fa "pcClosedRoots" (EVar "None")) (fa "pcLinked" (EVar "noLinkedRows")) (fa "pcEntries" (EListLit))))) (EVar "interpPasses")) (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EApp (EVar "Some") (EVar "dispositions"))) (EListLit)) (EVar "noLinkedRows")) (EVar "prog"))))))
(DTypeSig false "lowerProgramWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram")))))))
(DFunDef false "lowerProgramWith" ((PVar "facts") (PVar "dispositions") (PVar "pins") (PVar "linked") (PVar "prog")) (EBlock (DoLet false false (PVar "origins") (EApp (EApp (EVar "originsFor") (EVar "facts")) (EVar "prog"))) (DoLet false false (PVar "groups") (EApp (EApp (EVar "lowerGroupsRaw") (EVar "facts")) (EVar "prog"))) (DoLet false false (PVar "ctorTypes") (EApp (EVar "buildCtorToType") (EVar "prog"))) (DoLet false false (PVar "impls") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplsRaw") (EVar "facts")) (EApp (EVar "buildIfaceDispatch") (EVar "prog"))) (EApp (EVar "instanceReqCounts") (EVar "prog"))) (EApp (EVar "declaredMethodArities") (EVar "prog"))) (EVar "dispositions")) (EApp (EApp (EVar "heirsOf") (EVar "linked")) (EVar "prog"))) (EVar "prog"))) (DoLet false false (PVar "symbols") (EApp (EApp (EApp (EApp (EVar "projectOrigins") (EVar "origins")) (EVar "groups")) (EVar "ctorTypes")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EVar "stampImplSymbolsWith") (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit"))) (EVar "pins")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EApp (EVar "ctorArities") (EVar "prog"))) (EVar "ctorTypes")) (EVar "impls")) (EApp (EVar "methodContextSlotCounts") (EVar "prog"))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (EVar "symbols"))))))))))
(DTypeSig false "noLetCheck" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "noLetCheck" (PWild) (EVar "False"))
(DTypeSig false "patCanMiss" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "patCanMiss" (PWild (PCon "PWild")) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PVar" PWild PWild PWild)) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PLit" (PCon "LUnit"))) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PLit" PWild)) (EVar "True"))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "patCanMiss") (EVar "sib")) (EVar "p")))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patCanMiss") (EVar "sib"))) (EVar "ps")))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBinOp "||" (EApp (EApp (EVar "ctorHasSibling") (EVar "sib")) (EVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "patCanMiss") (EVar "sib"))) (EVar "ps"))))
(DFunDef false "patCanMiss" (PWild (PCon "PRec" PWild PWild PWild PWild)) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (POr (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild))) (EVar "True"))
(DTypeSig false "ctorHasSibling" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorHasSibling" ((PVar "sib") (PVar "c")) (EApp (EApp (EVar "optionOr") (EVar "True")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "sib"))))
(DTypeSig false "siblingTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Bool"))))
(DFunDef false "siblingTable" ((PVar "t")) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EVar "typeCtorCounts") (EVar "t")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "siblingRows") (EVar "counts")) (EVar "t")) (EVar "omEmpty")))))
(DTypeSig false "typeCtorCounts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "typeCtorCounts" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "typeCtorCounts" ((PCons (PTuple PWild (PVar "ty")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "n") (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EVar "acc")) (arm (PCon "Some" (PVar "k")) () (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (arm (PCon "None") () (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "typeCtorCounts") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "ty")) (EVar "n")) (EVar "acc"))))))
(DTypeSig false "siblingRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyApp (TyCon "OrdMap") (TyCon "Bool"))))))
(DFunDef false "siblingRows" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "siblingRows" ((PVar "counts") (PCons (PTuple (PVar "c") (PVar "ty")) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "acc")) (EApp (EApp (EApp (EVar "siblingRows") (EVar "counts")) (EVar "rest")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "many") (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EVar "counts")) (arm (PCon "Some" (PVar "k")) () (EBinOp ">" (EVar "k") (ELit (LInt 1)))) (arm (PCon "None") () (EVar "True")))) (DoExpr (EApp (EApp (EApp (EVar "siblingRows") (EVar "counts")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "many")) (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "letDecisionSite" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "letDecisionSite" ((PVar "t")) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PCon "LetRefuted" (PVar "l"))) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None"))))
(DTypeSig false "refoldProgram" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "refoldProgram" ((PVar "keep") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") (PVar "mctx") (PVar "facts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EApp (EVar "refoldBind") (EVar "keep"))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EApp (EVar "refoldImpl") (EVar "keep"))) (EVar "implEntries"))) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "refoldBind" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "refoldBind" ((PVar "keep") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "refoldClause") (EVar "keep"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "refoldClause" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "refoldClause" ((PVar "keep") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))))
(DTypeSig false "refoldImpl" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "refoldImpl" ((PVar "keep") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "ps")) (EVar "pats")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body")))))
(DFunDef false "refoldImpl" ((PVar "keep") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "ifaceId") (PVar "tag") (PVar "key") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceId")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "ps")) (EVar "pats")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body")))))
(DTypeSig false "refoldExpr" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CDecision" (PVar "scrut") (PList (PCon "CArm" (PVar "pat") (PList) (PVar "body"))) (PVar "tree"))) (EIf (EBinOp "&&" (EApp (EVar "isSomeLoc") (EApp (EVar "letDecisionSite") (EVar "tree"))) (EApp (EVar "not") (EApp (EVar "keep") (EVar "pat")))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "refoldArm") (EVar "keep"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "refoldExpr" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "refoldExpr" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CApp" (PVar "f") (PVar "xs") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "f"))) (EApp (EApp (EVar "map") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "xs"))) (EVar "site")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e1"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e2"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EVar "refoldBind") (EVar "keep"))) (EVar "binds"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "refoldArm") (EVar "keep"))) (EVar "arms"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "c"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "t"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "l"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "es"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "es"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "refoldField") (EVar "keep"))) (EVar "fields"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CFieldAccess" (PVar "ex") (PVar "f") (PVar "n") (PVar "o"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "ex"))) (EVar "f")) (EVar "n")) (EVar "o")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "refoldField") (EVar "keep"))) (EVar "fields"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "refoldField") (EVar "keep"))) (EVar "fields"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "es"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "lo"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "lo"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "stmts"))))
(DFunDef false "refoldExpr" (PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "r") (PVar "ir") (PVar "mr")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "r")) (EVar "ir")) (EVar "mr"))))
(DFunDef false "refoldExpr" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DTypeSig false "refoldStmts" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "refoldStmts" (PWild (PList)) (EListLit))
(DFunDef false "refoldStmts" ((PVar "keep") (PList (PCon "CSExpr" (PCon "CDecision" (PVar "scrut") (PList (PCon "CArm" (PVar "pat") (PList) (PCon "CBlock" (PVar "rest")))) (PVar "tree"))))) (EIf (EApp (EVar "isSomeLoc") (EApp (EVar "letDecisionSite") (EVar "tree"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (DoExpr (EIf (EApp (EVar "keep") (EVar "pat")) (EBlock (DoLet false false (PVar "body") (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EApp (EVar "CLit") (EVar "LUnit")) (EApp (EVar "CBlock") (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest"))))) (DoExpr (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut2")) (EListLit (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EListLit)) (EVar "body")))) (EVar "tree")))))) (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "scrut2")) (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refoldStmts" ((PVar "keep") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "refoldStmt") (EVar "keep")) (EVar "s")) (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest"))))
(DTypeSig false "refoldStmt" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "refoldStmt" ((PVar "keep") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DFunDef false "refoldStmt" ((PVar "keep") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EVar "pat")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DFunDef false "refoldStmt" ((PVar "keep") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DTypeSig false "refoldArm" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "refoldArm" ((PVar "keep") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EVar "map") (EApp (EVar "refoldGuard") (EVar "keep"))) (EVar "guards"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))))
(DFunDef false "refoldArm" ((PVar "keep") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EApp (EVar "map") (EApp (EVar "refoldGuard") (EVar "keep"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "refoldGuard" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "refoldGuard" ((PVar "keep") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DFunDef false "refoldGuard" ((PVar "keep") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DTypeSig false "refoldField" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "refoldField" ((PVar "keep") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DTypeSig false "isSomeLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))
(DFunDef false "isSomeLoc" ((PCon "Some" PWild)) (EVar "True"))
(DFunDef false "isSomeLoc" ((PCon "None")) (EVar "False"))
(DTypeSig true "lowerProgramEmitWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))
(DFunDef false "lowerProgramEmitWith" ((PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "wholeProgramConfig")) (EVar "facts")) (EListLit)) (EVar "prog")))
(DTypeSig true "wholeProgramConfig" (TyCon "PassConfig"))
(DFunDef false "wholeProgramConfig" () (ERecordUpdate (EVar "defaultPassConfig") ((fa "wholeProgram" (EVar "True")))))
(DTypeSig true "lowerProgramEmitChecked" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))))
(DFunDef false "lowerProgramEmitChecked" ((PVar "config") (PVar "facts") (PVar "pins") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitConfigured") (EVar "config")) (EVar "facts")) (EVar "pins")) (EVar "prog"))))
(DTypeSig true "lowerProgramEmitConfigured" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun"))))))
(DFunDef false "lowerProgramEmitConfigured" ((PVar "config")) (EApp (EApp (EApp (EVar "lowerProgramEmitPasses") (EVar "emitPasses")) (EVar "config")) (EVar "noLinkedRows")))
(DTypeSig true "lowerProgramEmitLinked" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))))
(DFunDef false "lowerProgramEmitLinked" ((PVar "linked") (PVar "config") (PVar "facts") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitPasses") (EVar "emitPasses")) (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False"))))) (EVar "linked")) (EVar "facts")) (EListLit)) (EVar "prog"))))
(DTypeSig true "lowerProgramEmitReported" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "PassRun") (TyCon "String")))))))
(DFunDef false "lowerProgramEmitReported" ((PVar "config") (PVar "facts") (PVar "pins") (PVar "prog")) (EBlock (DoLet false false (PVar "report") (EApp (EVar "Ref") (ELit (LString "[dictionary-specialization v1]\nskipped: untyped-lowering\n[/dictionary-specialization]")))) (DoLet false true (PVar "specialize") (ELam ((PVar "excluded")) (ELam ((PVar "p")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "text")) (EApp (EApp (EApp (EVar "specializeWithReport") (EVar "defaultSpecializeBudget")) (EVar "excluded")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "report")) (EVar "text"))) (DoExpr (EVar "out")))))) (DoLet false false (PVar "run") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitPasses") (EApp (EVar "emitPassesWith") (EVar "specialize"))) (EVar "config")) (EVar "noLinkedRows")) (EVar "facts")) (EVar "pins")) (EVar "prog"))) (DoExpr (ETuple (EVar "run") (EUnOp "!" (EVar "report"))))))
(DTypeSig false "lowerProgramEmitPasses" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyFun (TyCon "PassConfig") (TyFun (TyCon "LinkedRows") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun"))))))))
(DFunDef false "lowerProgramEmitPasses" ((PVar "passes") (PVar "config") (PVar "linked") (PVar "facts") (PVar "pins") (PVar "prog")) (EBlock (DoLet false false (PVar "sited") (EApp (EApp (EApp (EVar "siteTrapCalls") (EVar "facts")) (EVar "linked")) (EVar "prog"))) (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EFieldAccess (EVar "facts") "pfDispositions")) (EVar "pins")) (EVar "linked")) (EVar "sited"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPassCtx") (EVar "config")) (EVar "linked")) (EVar "facts")) (EVar "sited")) (EVar "prog")) (EVar "lowered"))) (EVar "passes")) (EVar "lowered")))))
(DTypeSig false "emitPassCtx" (TyFun (TyCon "PassConfig") (TyFun (TyCon "LinkedRows") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "PassCtx"))))))))
(DFunDef false "emitPassCtx" ((PVar "config") (PVar "linked") (PVar "facts") (PVar "sited") (PVar "prog") (PCon "CProgram" PWild PWild PWild (PVar "entries") PWild PWild)) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "sited")) (fa "pcLowering" (EMatch (EFieldAccess (EVar "facts") "pfDispositions") (arm (PCon "Some" PWild) () (EVar "TypedLowering")) (arm (PCon "None") () (EVar "UntypedLowering")))) (fa "pcFieldOrders" (EApp (EVar "declaredRecordFieldOrders") (EVar "prog"))) (fa "pcNoInline" (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "prog")) (EFieldAccess (EVar "config") "noInline"))) (fa "pcWholeProgram" (EFieldAccess (EVar "config") "wholeProgram")) (fa "pcInterpreted" (EFieldAccess (EVar "config") "interpreted")) (fa "pcJitted" (EFieldAccess (EVar "config") "jitted")) (fa "pcClosedRoots" (EFieldAccess (EVar "config") "closedRoots")) (fa "pcLinked" (EVar "linked")) (fa "pcEntries" (EVar "entries")))))
(DTypeSig true "lowerUnit" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "CProgram") (TyCon "CProgram")))))))
(DFunDef false "lowerUnit" ((PVar "linked") (PVar "config") (PVar "facts") (PVar "prog")) (EBlock (DoLet false false (PVar "unitConfig") (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False"))))) (DoLet false false (PVar "sited") (EApp (EApp (EApp (EVar "siteTrapCalls") (EVar "facts")) (EVar "linked")) (EVar "prog"))) (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EFieldAccess (EVar "facts") "pfDispositions")) (EListLit)) (EVar "linked")) (EVar "sited"))) (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPassCtx") (EVar "unitConfig")) (EVar "linked")) (EVar "facts")) (EVar "sited")) (EVar "prog")) (EVar "lowered"))) (DoLet false false (PTuple (PVar "optimising") (PVar "preparing")) (EApp (EApp (EApp (EVar "passesUpTo") (ELit (LString "direct-sole-impl"))) (EVar "emitPasses")) (EListLit))) (DoLet false false (PVar "optimised") (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "unitConfig")) (EVar "ctx")) (EVar "optimising")) (EVar "lowered")))) (DoExpr (ETuple (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "unitConfig")) (EVar "ctx")) (EVar "preparing")) (EVar "optimised"))) (EVar "optimised")))))
(DTypeSig false "passesUpTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))))))
(DFunDef false "passesUpTo" (PWild (PList) (PVar "before")) (ETuple (EApp (EVar "reverseL") (EVar "before")) (EListLit)))
(DFunDef false "passesUpTo" ((PVar "name") (PCons (PVar "pass") (PVar "rest")) (PVar "before")) (EIf (EBinOp "==" (EFieldAccess (EVar "pass") "passName") (EVar "name")) (ETuple (EApp (EVar "reverseL") (EVar "before")) (EBinOp "::" (EVar "pass") (EVar "rest"))) (EApp (EApp (EApp (EVar "passesUpTo") (EVar "name")) (EVar "rest")) (EBinOp "::" (EVar "pass") (EVar "before")))))
(DTypeSig false "emitDeclFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins")) (TyFun (TyCon "LinkedRows") (TyCon "DeclFacts"))))))
(DFunDef false "emitDeclFacts" ((PVar "facts") (PVar "decls") (PVar "symbols") (PVar "linked")) (EBlock (DoLet false false (PVar "reqs") (EApp (EVar "instanceReqCounts") (EVar "decls"))) (DoLet false false (PVar "table") (EApp (EApp (EVar "optionOr") (EVar "emptyDispositionTable")) (EFieldAccess (EVar "facts") "pfDispositions"))) (DoLet false false (PVar "declared") (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit")) (EApp (EVar "declaredIfaceWords") (EVar "decls")) (EListLit))) (DoLet false false (PVar "words") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "ifaceWordOfKey")) (EApp (EVar "omKeys") (EVar "reqs"))) (EVar "declared"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "withLinkedRows") (EVar "linked")) (ERecordCreate "DeclFacts" ((fa "factSymbolOrigins" (EVar "symbols")) (fa "factInitOrder" (EApp (EApp (EVar "map") (EApp (EVar "lowerInitOrders") (EVar "symbols"))) (EFieldAccess (EVar "facts") "pfInitOrders"))) (fa "factRequires" (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "reqs")))))) (EApp (EVar "omKeys") (EVar "reqs")))) (fa "factSupers" (EApp (EApp (EVar "map") (ELam ((PVar "w")) (ETuple (EVar "w") (EApp (EApp (EVar "ifaceSuperCount") (EVar "w")) (EVar "table"))))) (EVar "words"))) (fa "factBinders" (EListLit)) (fa "factMethodResults" (EApp (EVar "methodResultFacts") (EVar "decls"))) (fa "factEntryOutcome" (EApp (EVar "entryFact") (EVar "facts"))) (fa "factExterns" (EVar "omEmpty")) (fa "factManifests" (EFieldAccess (EVar "facts") "pfManifests")) (fa "factLinked" (EVar "noLinkedRows")) (fa "factConstructors" (EVar "None"))))))))
(DTypeSig false "declaredIfaceWords" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredIfaceWords" ((PVar "decls")) (ELetGroup ((lgb "wordOf" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "wordOf") (EVar "d"))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o"))) true)) (EListLit (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName")))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "flatMap") (EVar "wordOf")) (EVar "decls"))))
(DTypeSig false "lowerInitOrders" (TyFun (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "lowerInitOrders" ((PCon "None") PWild) (EApp (EVar "panic") (ELit (LString "internal error: a carried initialisation order without symbol origins"))))
(DFunDef false "lowerInitOrders" ((PCon "Some" (PVar "symbols")) (PVar "orders")) (EBlock (DoLet false false (PVar "functions") (EFieldAccess (EVar "symbols") "functions")) (DoLet false false (PVar "byOrigin") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "functions")) (arm (PCon "Some" (PAs "origin" (PCon "ModuleOrigin" PWild PWild))) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "originKey") (EVar "origin"))) (EVar "name")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "omKeys") (EVar "functions")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "names"))) (ETuple (EVar "mid") (EApp (EApp (EVar "filterMap") (ELam ((PVar "src")) (EApp (EApp (EVar "omLookup") (EApp (EVar "originKey") (EApp (EApp (EVar "ModuleOrigin") (EVar "mid")) (EVar "src")))) (EVar "byOrigin")))) (EVar "names"))))) (EVar "orders")))))
(DTypeSig false "entryFact" (TyFun (TyCon "ProgramFacts") (TyApp (TyCon "Option") (TyCon "EntryFact"))))
(DFunDef false "entryFact" ((PVar "facts")) (EApp (EApp (EVar "map") (ELam ((PVar "outcome")) (ERecordCreate "EntryFact" ((fa "entryMainIsUnit" (EFieldAccess (EVar "outcome") "eoMainIsUnit")) (fa "entryMainIsFloat" (EFieldAccess (EVar "outcome") "eoMainIsFloat")))))) (EFieldAccess (EVar "facts") "pfEntryOutcome")))
(DTypeSig false "withDeclFacts" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "withDeclFacts" ((PVar "facts") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "cprogramSymbolOrigins" (TyFun (TyCon "CProgram") (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins"))))
(DFunDef false "cprogramSymbolOrigins" ((PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts"))) (EFieldAccess (EVar "facts") "factSymbolOrigins"))
(DTypeSig false "projectOrigins" (TyFun (TyCon "SymbolOrigins") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "CoreSymbolOrigins"))))))
(DFunDef false "projectOrigins" ((PVar "origins") (PVar "groups") (PVar "constructors") (PVar "impls")) (ERecordCreate "CoreSymbolOrigins" ((fa "functions" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") PWild PWild (PVar "bid"))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EVar "functionOrigin") (EVar "origins")) (EVar "bid")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting Core function"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "groups"))) (fa "constructors" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "owner"))) (EBlock (DoLet false false (PVar "sourceRows") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "symbol origin: missing constructor owner"))) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors")))) (DoLet false false (PVar "origin") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "symbol origin: missing constructor"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "sourceRows")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "acc")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting Core constructor"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "rows"))) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "constructors"))) (fa "impls" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "entry")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EVar "entry"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "origins") "impls")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "mid")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "impls"))))))
(DTypeSig false "stampBinders" (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "stampBinders" ((PVar "lowering") (PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "Ref") (EVar "BM.empty"))) (DoLet false false (PVar "stamped") (EApp (EApp (EVar "mapProgramBinders") (EApp (EApp (EApp (EVar "stampVisit") (EVar "lowering")) (EVar "table")) (EVar "rows"))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "withBinderRows") (EApp (EVar "BM.values") (EUnOp "!" (EVar "rows")))) (EVar "stamped")))))
(DTypeSig true "stampUntypedBindersWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampUntypedBindersWith" ((PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EVar "stampBinders") (EVar "UntypedLowering")) (EFieldAccess (EVar "facts") "pfBinders")) (EVar "prog")))
(DData Private "Lowering" () ((variant "TypedLowering" (ConPos)) (variant "UntypedLowering" (ConPos))) ())
(DTypeSig false "stampVisit" (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow"))) (TyFun (TyCon "BinderSite") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyCon "BinderId"))))))))
(DFunDef false "stampVisit" ((PVar "lowering") (PVar "table") (PVar "rows") (PVar "site") (PVar "x") (PAs "bid" (PCon "BinderId" PWild (PVar "n")))) (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "row")) (EUnOp "!" (EVar "rows"))))) (arm (PCon "None") () (EMatch (EVar "lowering") (arm (PCon "TypedLowering") () (ELit LUnit)) (arm (PCon "UntypedLowering") () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EApp (EApp (EVar "untypedRow") (EVar "bid")) (EVar "x")) (EVar "site"))) (EUnOp "!" (EVar "rows"))))))))) (DoExpr (EVar "bid"))) (EBlock (DoLet false false (PVar "fresh") (EApp (EVar "freshBinderId") (ELit (LString "")))) (DoLet false false (PVar "ord") (EApp (EVar "binderOrdinal") (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "ord")) (EApp (EApp (EApp (EVar "mintedRow") (EVar "fresh")) (EVar "x")) (EVar "site"))) (EUnOp "!" (EVar "rows"))))) (DoExpr (EVar "fresh")))))
(DTypeSig false "mintedRow" (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "BinderSite") (TyCon "BinderRow")))))
(DFunDef false "mintedRow" ((PVar "bid") (PVar "x") (PCon "PatternBinder" (PVar "hint"))) (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EMatch (EVar "hint") (arm (PCon "Some" (PVar "rhs")) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EApp (EVar "obviousRuntimeType") (EVar "rhs")))) (arm (PCon "None") () (EVar "RTValue")))) (fa "brReturns" (EVar "None")) (fa "brSigned" (EVar "False")))))
(DFunDef false "mintedRow" ((PVar "bid") (PVar "x") (PCon "FunctionBinder" (PVar "clauses"))) (EBlock (DoLet false false (PVar "ret") (EMatch (EVar "clauses") (arm (PList (PCon "CClause" PWild (PVar "body"))) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EApp (EVar "obviousRuntimeType") (EVar "body")))) (arm PWild () (EVar "RTValue")))) (DoLet false false (PVar "self") (EIf (EApp (EApp (EVar "allList") (EVar "clauseHasParams")) (EVar "clauses")) (EVar "RTValue") (EVar "ret"))) (DoExpr (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EVar "self")) (fa "brReturns" (EApp (EVar "Some") (EVar "ret"))) (fa "brSigned" (EVar "False")))))))
(DTypeSig false "untypedRow" (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "BinderSite") (TyCon "BinderRow")))))
(DFunDef false "untypedRow" ((PVar "bid") (PVar "x") (PVar "site")) (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EVar "RTValue")) (fa "brReturns" (EMatch (EVar "site") (arm (PCon "FunctionBinder" PWild) () (EApp (EVar "Some") (EVar "RTValue"))) (arm (PCon "PatternBinder" PWild) () (EVar "None")))) (fa "brSigned" (EVar "False")))))
(DTypeSig false "cprogramCtorTypes" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "cprogramCtorTypes" ((PCon "CProgram" PWild PWild (PVar "ctorTypes") PWild PWild PWild)) (EVar "ctorTypes"))
(DData Private "PassCtx" () ((variant "PassCtx" (ConNamed (field "pcFacts" (TyCon "ProgramFacts")) (field "pcDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "pcSited" (TyApp (TyCon "List") (TyCon "Decl"))) (field "pcLowering" (TyCon "Lowering")) (field "pcFieldOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "pcNoInline" (TyApp (TyCon "List") (TyCon "String"))) (field "pcWholeProgram" (TyCon "Bool")) (field "pcInterpreted" (TyCon "Bool")) (field "pcJitted" (TyCon "Bool")) (field "pcClosedRoots" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "pcLinked" (TyCon "LinkedRows")) (field "pcEntries" (TyApp (TyCon "List") (TyCon "CImplEntry")))))) ())
(DTypeSig false "namedPass" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PassCtx") (TyFun (TyCon "CProgram") (TyCon "CProgram"))) (TyApp (TyCon "CorePass") (TyCon "PassCtx")))))
(DFunDef false "namedPass" ((PVar "passName") (PVar "f")) (ERecordCreate "CorePass" ((fa "passName" (EVar "passName")) (fa "passRun" (EVar "f")))))
(DTypeSig false "programOrPanic" (TyFun (TyCon "PassRun") (TyCon "CProgram")))
(DFunDef false "programOrPanic" ((PVar "run")) (EMatch (EFieldAccess (EVar "run") "faults") (arm (PList) () (EFieldAccess (EVar "run") "program")) (arm (PCons (PVar "fault") PWild) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "core pass ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultPass"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultMessage"))) (ELit (LString "")))))))
(DTypeSig false "interpPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "interpPasses" () (EBinOp "::" (EApp (EApp (EVar "namedPass") (ELit (LString "refold-lets"))) (ELam (PWild (PVar "p")) (EApp (EApp (EVar "refoldProgram") (EVar "noLetCheck")) (EVar "p")))) (EVar "finishPasses")))
(DTypeSig false "emitPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "emitPasses" () (EApp (EVar "emitPassesWith") (EVar "specializeDictionaries")))
(DTypeSig false "emitPassesWith" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))) (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx")))))
(DFunDef false "emitPassesWith" ((PVar "specialize")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "decl-facts"))) (ELam ((PVar "c") (PVar "p")) (EApp (EVar "withConstructorPlan") (EApp (EApp (EVar "withDeclFacts") (EApp (EApp (EApp (EApp (EVar "emitDeclFacts") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcSited")) (EApp (EVar "cprogramSymbolOrigins") (EVar "p"))) (EFieldAccess (EVar "c") "pcLinked"))) (EVar "p"))))) (EApp (EApp (EVar "namedPass") (ELit (LString "reach"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "closedReach") (EVar "c")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "record-patterns"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "rewriteProgramRecPats") (EFieldAccess (EVar "c") "pcFieldOrders")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "refold-lets"))) (ELam (PWild (PVar "p")) (EApp (EApp (EVar "refoldProgram") (EApp (EVar "patCanMiss") (EApp (EVar "siblingTable") (EApp (EVar "cprogramCtorTypes") (EVar "p"))))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "take-lambda-params"))) (ELam (PWild (PVar "p")) (EApp (EVar "takeLambdaParams") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "saturate-extern-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "saturateExternCalls") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "specialize-dictionaries"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "specialize") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "rename-capturing-locals"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "renameCapturingLocals")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "inline-trivial-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "inlineTrivialCalls") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "propagate-literal-globals"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "propagateLiteralGlobals") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "inline-small-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EApp (EApp (EVar "inlineCallsFor") (EApp (EVar "inlineReach") (EVar "c"))) (EFieldAccess (EVar "c") "pcNoInline")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "simplify"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "simplifyProgram") (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "split-wrapped-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeOnly") (EVar "c")) (EApp (EVar "splitWrappedFunctions") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "specialize-static-args"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EVar "specializeStaticArgs") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "reinline-small-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EApp (EApp (EVar "inlineCallsFor") (EApp (EVar "inlineReach") (EVar "c"))) (EFieldAccess (EVar "c") "pcNoInline")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "resimplify"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EVar "simplifyProgram") (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "rewrap-forwards"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeOnly") (EVar "c")) (EVar "rewrapForwards")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "resaturate-extern-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "saturateExternCalls") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "direct-sole-impl"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EApp (EVar "wholeProgramOnly") (EFieldAccess (EVar "c") "pcWholeProgram")) (EApp (EVar "directSoleImpl") (EFieldAccess (EVar "c") "pcEntries")))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "lift-local-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "liftLocalFunctions")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "site-generic-int"))) (ELam ((PVar "c") (PVar "p")) (EIf (EFieldAccess (EVar "c") "pcInterpreted") (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "siteGenericInt") (EFieldAccess (EVar "c") "pcWholeProgram"))) (EVar "p"))))) (EApp (EApp (EVar "namedPass") (ELit (LString "mark-static-data"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (ELam ((PVar "q")) (EApp (EApp (EVar "markStaticData") (EApp (EVar "planConstructors") (EVar "q"))) (EVar "q")))) (EVar "p"))))) (EVar "finishPasses")) (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "lower-externs"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "lowerExterns") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))))))
(DTypeSig false "closedReach" (TyFun (TyCon "PassCtx") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "closedReach" ((PVar "c") (PVar "p")) (EMatch (EFieldAccess (EVar "c") "pcClosedRoots") (arm (PCon "Some" (PVar "roots")) () (EApp (EApp (EVar "reachProgram") (EVar "roots")) (EVar "p"))) (arm (PCon "None") () (EVar "p"))))
(DTypeSig false "wholeProgramOnly" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "wholeProgramOnly" ((PCon "True") (PVar "f") (PVar "p")) (EApp (EVar "f") (EVar "p")))
(DFunDef false "wholeProgramOnly" ((PCon "False") PWild (PVar "p")) (EVar "p"))
(DTypeSig false "typedOnly" (TyFun (TyCon "Lowering") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "typedOnly" ((PCon "TypedLowering") (PVar "f") (PVar "p")) (EApp (EVar "f") (EVar "p")))
(DFunDef false "typedOnly" ((PCon "UntypedLowering") PWild (PVar "p")) (EVar "p"))
(DTypeSig false "unlessJitted" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "unlessJitted" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EFieldAccess (EVar "c") "pcJitted") (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p"))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "nativeOnly" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EApp (EVar "wrapsFunctions") (EVar "c")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p")) (EVar "p")))
(DTypeSig false "wrapsFunctions" (TyFun (TyCon "PassCtx") (TyCon "Bool")))
(DFunDef false "wrapsFunctions" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EFieldAccess (EVar "c") "pcWholeProgram") (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "c") "pcLinked") "linkedUnit"))) (EApp (EVar "not") (EFieldAccess (EVar "c") "pcInterpreted"))) (EApp (EVar "not") (EFieldAccess (EVar "c") "pcJitted"))))
(DTypeSig false "inlineReach" (TyFun (TyCon "PassCtx") (TyCon "InlineReach")))
(DFunDef false "inlineReach" ((PVar "c")) (EIf (EFieldAccess (EVar "c") "pcInterpreted") (EVar "EverySmallCall") (EIf (EApp (EVar "wrapsFunctions") (EVar "c")) (EVar "ThroughWrappers") (EVar "PayingCalls"))))
(DTypeSig true "emitPassNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "emitPassNames" () (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "passName"))) (EVar "emitPasses")))
(DTypeSig false "finishPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "finishPasses" () (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "eta-saturate"))) (ELam (PWild (PVar "p")) (EApp (EVar "etaSaturateProgram") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "call-modes"))) (ELam (PWild (PVar "p")) (EApp (EVar "stampCallModes") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "tail-sites"))) (ELam (PWild (PVar "p")) (EApp (EVar "markTailSites") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "binder-stamps"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "stampBinders") (EFieldAccess (EVar "c") "pcLowering")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders")) (EVar "p"))))))
(DData Public "ArityEnv" () ((variant "ArityEnv" (ConPos (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))) ())
(DTypeAlias true "CallScope" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Int"))))
(DTypeSig true "programArities" (TyFun (TyCon "CProgram") (TyCon "ArityEnv")))
(DFunDef false "programArities" ((PCon "CProgram" (PVar "groups") (PVar "ctors") PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "tables") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedTables")) (DoExpr (EApp (EApp (EApp (EApp (EVar "ArityEnv") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "bindArityRow")) (EVar "groups"))) (EFieldAccess (EVar "tables") "ltArities"))) (EApp (EApp (EVar "omFromPairs") (EVar "ctors")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "entryArityRow")) (EVar "impls"))) (EFieldAccess (EVar "tables") "ltEntries"))) (EApp (EApp (EVar "leastEntryArities") (EVar "impls")) (EFieldAccess (EVar "tables") "ltLeast"))))))
(DTypeSig false "bindArityRow" (TyFun (TyCon "CBind") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "bindArityRow" ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (ETuple (EVar "name") (EApp (EVar "clausesArity") (EVar "clauses"))))
(DTypeSig false "clausesArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "clausesArity" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "clausesArity" ((PList)) (ELit (LInt 0)))
(DTypeSig true "entryArityRow" (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "entryArityRow" ((PVar "ent")) (ETuple (EApp (EApp (EVar "entryArityKey") (EApp (EVar "implEntryMethodName") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent"))) (EApp (EVar "entryValueArity") (EVar "ent"))))
(DTypeSig false "valueArity" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "valueArity" ((PVar "pats")) (EBinOp "-" (EApp (EVar "listLen") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))
(DTypeSig false "leastEntryArities" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "leastEntryArities" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "leastEntryArities" ((PCons (PVar "ent") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PTuple PWild (PVar "n")) (EApp (EVar "entryArityRow") (EVar "ent"))) (DoLet false false (PVar "m") (EApp (EVar "implEntryMethodName") (EVar "ent"))) (DoLet false false (PVar "least") (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "acc")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "min") (EVar "k")) (EVar "n"))) (arm (PCon "None") () (EVar "n")))) (DoExpr (EApp (EApp (EVar "leastEntryArities") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EVar "least")) (EVar "acc"))))))
(DTypeSig false "implEntryMethodName" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryMethodName" ((PCon "CImplEntry" (PVar "m") PWild PWild PWild)) (EVar "m"))
(DTypeSig true "definedArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "definedArityOf" ((PAs "env" (PCon "ArityEnv" PWild PWild (PVar "entries") PWild)) (PVar "scope") (PVar "expr")) (ELetGroup ((lgb "go" (clause ((PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "scope")) (arm (PCon "Some" (PVar "local")) () (EVar "local")) (arm (PCon "None") () (EApp (EApp (EVar "globalArityOf") (EVar "env")) (EVar "x"))))) (clause ((PCon "CMethod" (PVar "name") (PCon "MethodEvidence" PWild PWild (PCon "RKey" (PVar "key") PWild PWild) PWild PWild))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryArityKey") (EVar "name")) (EVar "key"))) (EVar "entries"))) (clause ((PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "lessDicts") (EApp (EVar "listLen") (EVar "routes"))) (EApp (EVar "go") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))))) (clause ((POr (PCon "CMethod" PWild PWild) (PCon "CLit" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CStatic" PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "expr"))))
(DTypeSig false "lessDicts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lessDicts" ((PVar "n") (PCon "Some" (PVar "k"))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (EVar "n"))))
(DFunDef false "lessDicts" (PWild (PCon "None")) (EVar "None"))
(DTypeSig false "globalArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "globalArityOf" ((PAs "env" (PCon "ArityEnv" PWild (PVar "ctors") PWild PWild)) (PVar "x")) (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "topArityOf") (EVar "env")) (EVar "x"))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "ctors")))) (EApp (EApp (EVar "topArityOf") (EVar "env")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x")))))
(DTypeSig false "topArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "topArityOf" ((PCon "ArityEnv" (PVar "top") PWild PWild PWild) (PVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "top")))
(DTypeSig true "callModeFor" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "CallMode"))))
(DFunDef false "callModeFor" ((PCon "None") PWild) (EVar "CallDynamic"))
(DFunDef false "callModeFor" ((PCon "Some" (PVar "k")) (PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "k")) (EVar "CallExact") (EIf (EBinOp "<" (EVar "n") (EVar "k")) (EApp (EVar "CallPartial") (EBinOp "-" (EVar "k") (EVar "n"))) (EApp (EVar "CallOver") (EBinOp "-" (EVar "n") (EVar "k"))))))
(DTypeSig true "bindLetScope" (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CallScope") (TyCon "CallScope")))))
(DFunDef false "bindLetScope" ((PCon "PVar" (PVar "x") PWild PWild) (PCon "CLam" (PAs "ps" (PCons PWild PWild)) PWild) (PVar "s")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "Some") (EApp (EVar "listLen") (EVar "ps")))) (EVar "s")))
(DFunDef false "bindLetScope" ((PVar "pat") PWild (PVar "s")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "s")))
(DTypeSig true "bindPatScope" (TyFun (TyCon "Pat") (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindPatScope" ((PVar "pat") (PVar "s")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "None")) (EVar "acc")))) (EVar "s")) (EApp (EVar "patBinders") (EVar "pat"))))
(DTypeSig true "bindPatsScope" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindPatsScope" ((PList) (PVar "s")) (EVar "s"))
(DFunDef false "bindPatsScope" ((PCons (PVar "p") (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "bindPatsScope") (EVar "rest")) (EApp (EApp (EVar "bindPatScope") (EVar "p")) (EVar "s"))))
(DTypeSig true "bindGroupScope" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindGroupScope" ((PList) (PVar "s")) (EVar "s"))
(DFunDef false "bindGroupScope" ((PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "bindGroupScope") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EApp (EVar "clausesArity") (EVar "clauses")))) (EVar "s"))))
(DData Private "EtaEnv" () ((variant "EtaEnv" (ConNamed (field "etaArities" (TyCon "ArityEnv")) (field "etaWork" (TyCon "OccurrenceWork"))))) ())
(DTypeSig false "etaSaturateProgram" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "etaSaturateProgram" ((PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "env") (ERecordCreate "EtaEnv" ((fa "etaArities" (EApp (EVar "programArities") (EVar "prog"))) (fa "etaWork" (EApp (EVar "occurrenceWork") (EVar "prog")))))) (DoLet false false (PVar "expanded") (EApp (EApp (EVar "map") (ELam ((PVar "ent")) (ETuple (EVar "ent") (EApp (EApp (EVar "etaEntry") (EVar "env")) (EVar "ent"))))) (EVar "impls"))) (DoLet false false (PVar "split") (EApp (EApp (EApp (EVar "splitEntryGroups") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "expanded"))) (EVar "omEmpty")) (EVar "omEmpty"))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "map") (EApp (EApp (EVar "pickMerged") (EVar "env")) (EVar "split"))) (EVar "expanded"))) (DoLet false false (PVar "stillSplit") (EApp (EApp (EApp (EVar "splitEntryGroups") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "merged"))) (EVar "omEmpty")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EApp (EVar "etaBind") (EVar "env"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EApp (EVar "keepWholeGroup") (EVar "stillSplit"))) (EVar "merged"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "takeLambdaParams" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "takeLambdaParams" ((PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "canMiss") (EApp (EVar "patCanMiss") (EApp (EVar "siblingTable") (EApp (EVar "cprogramCtorTypes") (EVar "prog"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EApp (EVar "takeBindLambda") (EVar "canMiss"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "takeBindLambda" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "takeBindLambda" ((PVar "canMiss") (PAs "b" (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PCon "CLam" (PAs "params" (PCons PWild PWild)) (PVar "body")))) (PVar "site") (PVar "bid")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "main"))) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EApp (EVar "listLen") (EVar "pats")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "canMiss")) (EVar "params")))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EVar "params"))) (EVar "body")))) (EVar "site")) (EVar "bid")) (EVar "b")))
(DFunDef false "takeBindLambda" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "pickMerged" (TyFun (TyCon "EtaEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry"))))))
(DFunDef false "pickMerged" ((PVar "env") (PVar "split") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "entryArityRow") (EVar "before")))) (EVar "split")) (ETuple (EVar "before") (EApp (EApp (EVar "etaEntry") (EVar "env")) (EApp (EVar "mergeEntryLambda") (EVar "before")))) (ETuple (EVar "before") (EVar "after"))))
(DTypeSig false "keepWholeGroup" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyCon "CImplEntry"))))
(DFunDef false "keepWholeGroup" ((PVar "split") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "entryArityRow") (EVar "before")))) (EVar "split")) (EVar "before") (EVar "after")))
(DTypeSig false "mergeEntryLambda" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "mergeEntryLambda" ((PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "pats2") (PVar "body2")) (EApp (EApp (EApp (EVar "mergeTailLambda") (EVar "declared")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2"))))))
(DFunDef false "mergeEntryLambda" ((PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "pats2") (PVar "body2")) (EApp (EApp (EApp (EVar "mergeTailLambda") (EVar "declared")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2"))))))
(DTypeSig false "mergeTailLambda" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "mergeTailLambda" ((PVar "declared") (PVar "pats") (PAs "body" (PCon "CLam" (PAs "lamPats" (PCons PWild PWild)) (PVar "inner")))) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EBinOp "+" (EApp (EVar "valueArity") (EVar "pats")) (EApp (EVar "listLen") (EVar "lamPats"))) (EVar "declared")) (EApp (EApp (EVar "allList") (EApp (EVar "isFreshVarPat") (EVar "bound"))) (EVar "lamPats"))) (EApp (EApp (EApp (EVar "mergeTailLambda") (EVar "declared")) (EBinOp "++" (EVar "pats") (EVar "lamPats"))) (EVar "inner")) (ETuple (EVar "pats") (EVar "body"))))))
(DFunDef false "mergeTailLambda" (PWild (PVar "pats") (PVar "body")) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig false "isFreshVarPat" (TyFun (TyCon "CallScope") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isFreshVarPat" ((PVar "bound") (PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound"))))
(DFunDef false "isFreshVarPat" (PWild PWild) (EVar "False"))
(DTypeSig false "splitEntryGroups" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "splitEntryGroups" ((PList) PWild (PVar "split")) (EVar "split"))
(DFunDef false "splitEntryGroups" ((PCons (PVar "ent") (PVar "rest")) (PVar "seen") (PVar "split")) (EBlock (DoLet false false (PTuple (PVar "key") (PVar "n")) (EApp (EVar "entryArityRow") (EVar "ent"))) (DoLet false false (PVar "split2") (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")) (arm (PCon "Some" (PVar "k")) () (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EVar "split") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "split")))) (arm (PCon "None") () (EVar "split")))) (DoExpr (EApp (EApp (EApp (EVar "splitEntryGroups") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "n")) (EVar "seen"))) (EVar "split2")))))
(DTypeSig false "etaBind" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "etaBind" ((PVar "env") (PAs "b" (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) (PVar "site") (PVar "bid")))) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EIf (EBinOp ">" (EVar "missing") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "etaClause") (EVar "missing")) (EVar "pats")) (EVar "body")))) (EVar "site")) (EVar "bid")) (EVar "b")))))
(DFunDef false "etaBind" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "etaEntry" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "etaEntry" ((PVar "env") (PAs "ent" (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "etaEntryClause") (EVar "env")) (EVar "declared")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PCon "CClause" (PVar "pats2") (PVar "body2"))) () (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2")))) (arm (PCon "None") () (EVar "ent"))))
(DFunDef false "etaEntry" ((PVar "env") (PAs "ent" (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "etaEntryClause") (EVar "env")) (EVar "declared")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PCon "CClause" (PVar "pats2") (PVar "body2"))) () (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2")))) (arm (PCon "None") () (EVar "ent"))))
(DTypeSig false "etaEntryClause" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CClause")))))))
(DFunDef false "etaEntryClause" ((PVar "env") (PVar "declared") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "room") (EBinOp "-" (EVar "declared") (EApp (EVar "valueArity") (EVar "pats")))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "min") (EVar "room")) (EVar "wanted"))) (DoExpr (EIf (EBinOp ">" (EVar "missing") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "etaClause") (EVar "missing")) (EVar "pats")) (EVar "body"))) (EVar "None")))))
(DTypeSig false "etaMissing" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PCon "CLet" PWild (PVar "pat") (PVar "rhs") (PVar "body"))) (EIf (EApp (EApp (EApp (EVar "isAtomicArg") (EFieldAccess (EVar "env") "etaWork")) (EVar "scope")) (EVar "rhs")) (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "rhs")) (EVar "scope"))) (EVar "body")) (ELit (LInt 0))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EIf (EApp (EApp (EVar "allList") (EVar "isFunctionBind")) (EVar "binds")) (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindGroupScope") (EVar "binds")) (EVar "scope"))) (EVar "body")) (ELit (LInt 0))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PVar "tailE")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EVar "spineOf") (EVar "tailE"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EApp (EApp (EVar "isAtomicArg") (EFieldAccess (EVar "env") "etaWork")) (EVar "scope"))) (EVar "args")) (EMatch (EApp (EApp (EApp (EVar "etaTargetArity") (EFieldAccess (EVar "env") "etaArities")) (EVar "scope")) (EVar "hd")) (arm (PCon "Some" (PVar "k")) () (EBinOp "-" (EVar "k") (EApp (EVar "listLen") (EVar "args")))) (arm (PCon "None") () (ELit (LInt 0)))) (ELit (LInt 0))))))
(DTypeSig false "etaTargetArity" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "etaTargetArity" ((PCon "ArityEnv" PWild PWild PWild (PVar "least")) PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild))) (EIf (EApp (EVar "isGivenRooted") (EVar "route")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "least")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "etaTargetArity" ((PVar "env") (PVar "scope") (PAs "h" (PCon "CMethod" PWild PWild))) (EApp (EApp (EApp (EVar "definedArityOf") (EVar "env")) (EVar "scope")) (EVar "h")))
(DFunDef false "etaTargetArity" ((PVar "env") (PVar "scope") (PAs "h" (PCon "CDict" PWild PWild))) (EApp (EApp (EApp (EVar "definedArityOf") (EVar "env")) (EVar "scope")) (EVar "h")))
(DFunDef false "etaTargetArity" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "spineOf" (TyFun (TyCon "CExpr") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "spineOf" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "inner")) (EApp (EVar "spineOf") (EVar "f"))) (DoExpr (ETuple (EVar "hd") (EBinOp "++" (EVar "inner") (EVar "args"))))))
(DFunDef false "spineOf" ((PVar "e")) (ETuple (EVar "e") (EListLit)))
(DTypeSig false "isFunctionBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isFunctionBind" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (EVar "clauseHasParams")) (EVar "clauses")))
(DTypeSig false "clauseHasParams" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "clauseHasParams" ((PCon "CClause" (PVar "pats") PWild)) (EApp (EVar "isNonEmptyL") (EVar "pats")))
(DTypeSig false "etaClause" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CClause")))))
(DFunDef false "etaClause" ((PVar "missing") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "map") (EVar "etaParamName")) (EApp (EApp (EVar "range") (EApp (EVar "listLen") (EVar "pats"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "pats")) (EVar "missing"))))) (DoExpr (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "noDeclLoc")) (EVar "noBinderId")))) (EVar "fresh")))) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))) (EVar "fresh")))))))
(DTypeSig false "etaParamName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "etaParamName" ((PVar "i")) (EBinOp "++" (ELit (LString "$eta_")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig false "applyAtTail" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "applyAtTail" ((PCon "CLet" (PVar "r") (PVar "pat") (PVar "rhs") (PVar "body")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EVar "rhs")) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EVar "args"))))
(DFunDef false "applyAtTail" ((PCon "CLetGroup" (PVar "binds") (PVar "body")) (PVar "args")) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EVar "args"))))
(DFunDef false "applyAtTail" ((PVar "body") (PVar "args")) (EApp (EApp (EVar "mkApp") (EVar "body")) (EVar "args")))
(DTypeSig true "stampCallModes" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "stampCallModes" ((PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "env") (EApp (EVar "programArities") (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsBind") (EVar "env")) (EVar "omEmpty"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EApp (EVar "callsEntry") (EVar "env"))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "callsBind" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "callsBind" ((PVar "env") (PVar "scope") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsClause") (EVar "env")) (EVar "scope"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "callsClause" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "callsClause" ((PVar "env") (PVar "scope") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "scope"))) (EVar "body"))))
(DTypeSig false "callsEntry" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "callsEntry" ((PVar "env") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DFunDef false "callsEntry" ((PVar "env") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DTypeSig false "callsExpr" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild (PVar "tailPos") (PVar "loc")))) (EBlock (DoLet false false (PVar "args2") (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "f")) (arm (PCon "CApp" (PVar "hd") (PVar "inner") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callsApp") (EVar "env")) (EVar "scope")) (EVar "hd")) (EBinOp "++" (EVar "inner") (EVar "args2"))) (EVar "tailPos")) (EVar "loc"))) (arm (PVar "hd") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callsApp") (EVar "env")) (EVar "scope")) (EVar "hd")) (EVar "args2")) (EVar "tailPos")) (EVar "loc")))))))
(DFunDef false "callsExpr" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "callsExpr" (PWild PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "scope"))) (EVar "body"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "rhs")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EIf (EVar "recF") (EVar "inner") (EVar "scope"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindGroupScope") (EVar "binds")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsBind") (EVar "env")) (EVar "inner"))) (EVar "binds"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsArm") (EVar "env")) (EVar "scope"))) (EVar "arms"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsArm") (EVar "env")) (EVar "scope"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "c"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "t"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "l"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "t") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "x"))) (EVar "t")) (EVar "loc")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "es"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "es"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsField") (EVar "env")) (EVar "scope"))) (EVar "fields"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsField") (EVar "env")) (EVar "scope"))) (EVar "fields"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsField") (EVar "env")) (EVar "scope"))) (EVar "fields"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "es"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "lo"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "lo"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "stmts"))))
(DFunDef false "callsExpr" (PWild PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "r") (PVar "ir") (PVar "mr")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "r")) (EVar "ir")) (EVar "mr"))))
(DFunDef false "callsExpr" (PWild PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))))
(DTypeSig false "callsApp" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyCon "CExpr"))))))))
(DFunDef false "callsApp" ((PVar "env") (PVar "scope") (PVar "hd") (PVar "args") (PVar "tailPos") (PVar "loc")) (EApp (EApp (EApp (EVar "CApp") (EVar "hd")) (EVar "args")) (EApp (EApp (EApp (EVar "CallSite") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EApp (EVar "definedArityOf") (EVar "env")) (EVar "scope")) (EVar "hd"))) (EApp (EVar "listLen") (EVar "args")))) (EVar "tailPos")) (EVar "loc"))))
(DTypeSig false "callsArm" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "callsArm" ((PVar "env") (PVar "scope") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (DoLet false false (PTuple (PVar "guards2") (PVar "bodyScope")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EVar "inner")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards2")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "bodyScope")) (EVar "body"))))))
(DFunDef false "callsArm" ((PVar "env") (PVar "scope") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoLet false false (PTuple (PVar "guards2") PWild) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards2")) (EVar "owner")))))
(DTypeSig false "callsGuards" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CallScope"))))))
(DFunDef false "callsGuards" (PWild (PVar "scope") (PList)) (ETuple (EListLit) (EVar "scope")))
(DFunDef false "callsGuards" ((PVar "env") (PVar "scope") (PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "out")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EVar "scope")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "c"))) (EVar "rest2")) (EVar "out")))))
(DFunDef false "callsGuards" ((PVar "env") (PVar "scope") (PCons (PCon "CGBind" (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "out")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EVar "rest2")) (EVar "out")))))
(DTypeSig false "callsStmts" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "callsStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "rest"))))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "e")) (EVar "scope"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EIf (EVar "recF") (EVar "inner") (EVar "scope"))) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "inner")) (EVar "rest"))))))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "rest"))))
(DTypeSig false "callsField" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CField") (TyCon "CField")))))
(DFunDef false "callsField" ((PVar "env") (PVar "scope") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))))
(DTypeSig true "markTailSites" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "markTailSites" ((PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EVar "tailBind")) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EVar "tailEntry")) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "tailBind" (TyFun (TyCon "CBind") (TyCon "CBind")))
(DFunDef false "tailBind" ((PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (EVar "tailClause")) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "tailClause" (TyFun (TyCon "CClause") (TyCon "CClause")))
(DFunDef false "tailClause" ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EApp (EVar "isNonEmptyL") (EVar "pats"))) (EVar "body"))))
(DTypeSig false "tailEntry" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "tailEntry" ((PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EApp (EVar "isNonEmptyL") (EVar "pats"))) (EVar "body")))))
(DFunDef false "tailEntry" ((PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EApp (EVar "isNonEmptyL") (EVar "pats"))) (EVar "body")))))
(DTypeSig false "tailExpr" (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" (PVar "mode") PWild (PVar "loc")))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "f"))) (EApp (EApp (EVar "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EBinOp "&&" (EVar "tl") (EApp (EVar "not") (EApp (EVar "isPartialMode") (EVar "mode"))))) (EVar "loc"))))
(DFunDef false "tailExpr" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "tailExpr" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "tailExpr" (PWild (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EVar "True")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "rhs"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EVar "tailBind")) (EVar "binds"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "tailArm") (EVar "tl"))) (EVar "arms"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "tailArm") (EVar "tl"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "c"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "t"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e"))))
(DFunDef false "tailExpr" (PWild (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "l"))) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "tailExpr" (PWild (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "tailExpr" (PWild (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "es"))))
(DFunDef false "tailExpr" (PWild (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "es"))))
(DFunDef false "tailExpr" (PWild (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EVar "tailField")) (EVar "fields"))))
(DFunDef false "tailExpr" (PWild (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "tailExpr" (PWild (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "base"))) (EApp (EApp (EVar "map") (EVar "tailField")) (EVar "fields"))))
(DFunDef false "tailExpr" (PWild (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "base"))) (EApp (EApp (EVar "map") (EVar "tailField")) (EVar "fields"))))
(DFunDef false "tailExpr" (PWild (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "es"))))
(DFunDef false "tailExpr" (PWild (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "lo"))) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "tailExpr" (PWild (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "lo"))) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "tailStmts") (EVar "tl")) (EVar "stmts"))))
(DFunDef false "tailExpr" (PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "r") (PVar "ir") (PVar "mr")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "r")) (EVar "ir")) (EVar "mr"))))
(DFunDef false "tailExpr" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e"))))
(DTypeSig true "isPartialMode" (TyFun (TyCon "CallMode") (TyCon "Bool")))
(DFunDef false "isPartialMode" ((PCon "CallPartial" PWild)) (EVar "True"))
(DFunDef false "isPartialMode" ((PCon "CallExact")) (EVar "False"))
(DFunDef false "isPartialMode" ((PCon "CallOver" PWild)) (EVar "False"))
(DFunDef false "isPartialMode" ((PCon "CallDynamic")) (EVar "False"))
(DTypeSig false "tailArm" (TyFun (TyCon "Bool") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "tailArm" ((PVar "tl") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EVar "map") (EVar "tailGuard")) (EVar "guards"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailArm" (PWild (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EApp (EVar "map") (EVar "tailGuard")) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "tailGuard" (TyFun (TyCon "CGuard") (TyCon "CGuard")))
(DFunDef false "tailGuard" ((PCon "CGBool" (PVar "c"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "c"))))
(DFunDef false "tailGuard" ((PCon "CGBind" (PVar "pat") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EVar "pat")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DTypeSig false "tailStmts" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "tailStmts" (PWild (PList)) (EListLit))
(DFunDef false "tailStmts" ((PVar "tl") (PList (PCon "CSExpr" (PVar "e")))) (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e")))))
(DFunDef false "tailStmts" ((PVar "tl") (PCons (PVar "st") (PVar "rest"))) (EBinOp "::" (EApp (EVar "tailStmt") (EVar "st")) (EApp (EApp (EVar "tailStmts") (EVar "tl")) (EVar "rest"))))
(DTypeSig false "tailStmt" (TyFun (TyCon "CStmt") (TyCon "CStmt")))
(DFunDef false "tailStmt" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DFunDef false "tailStmt" ((PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DFunDef false "tailStmt" ((PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DTypeSig false "tailField" (TyFun (TyCon "CField") (TyCon "CField")))
(DFunDef false "tailField" ((PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DTypeSig false "siteTrapCalls" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "siteTrapCalls" ((PVar "facts") (PVar "linked") (PVar "prog")) (EBlock (DoLet false false (PVar "linkedNames") (EFieldAccess (EFieldAccess (EVar "linked") "linkedTables") "ltArities")) (DoLet false false (PVar "twins") (EApp (EVar "indexTwins") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "linkedNames")))) (EVar "indexTwinNames"))) (EApp (EApp (EVar "topFunNames") (EVar "prog")) (EVar "omEmpty"))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EVar "siteTrapDecl") (EVar "facts")) (EVar "twins"))) (EVar "prog")))))
(DTypeSig false "siteTrapDecl" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "siteTrapDecl" ((PVar "facts") (PVar "twins") (PVar "d")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "declBinders") (EVar "d"))) (DoLet false false (PVar "panicFree") (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "panic"))) (EVar "binders")) (EApp (EApp (EVar "contains") (ELit (LString "panicAt"))) (EVar "binders"))))) (DoExpr (EMatch (EApp (EApp (EVar "mapProg") (EApp (EApp (EApp (EVar "siteTrapExpr") (EVar "facts")) (EVar "panicFree")) (EVar "twins"))) (EListLit (EVar "d"))) (arm (PList (PVar "d2")) () (EVar "d2")) (arm PWild () (EVar "d"))))))
(DTypeSig false "siteTrapExpr" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "siteTrapExpr" (PWild (PVar "panicFree") (PVar "_twins") (PAs "e" (PCon "EApp" (PVar "h") (PVar "m")))) (EIf (EBinOp "&&" (EVar "panicFree") (EApp (EVar "isPanicHead") (EVar "h"))) (EApp (EApp (EApp (EApp (EVar "sitedCall") (EApp (EVar "exprStartLoc") (EVar "e"))) (EApp (EVar "EVar") (ELit (LString "panicAt")))) (EListLit (EVar "m"))) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "siteTrapExpr" ((PVar "facts") PWild (PVar "twins") (PAs "e" (PCon "EApp" (PCon "EApp" (PVar "h") (PVar "a")) (PVar "i")))) (EMatch (EApp (EApp (EApp (EVar "indexTwinOf") (EVar "facts")) (EVar "twins")) (EVar "h")) (arm (PCon "Some" (PVar "twin")) () (EApp (EApp (EApp (EApp (EVar "sitedCall") (EApp (EVar "exprStartLoc") (EVar "e"))) (EApp (EVar "EVar") (EVar "twin"))) (EListLit (EVar "a") (EVar "i"))) (EVar "e"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "siteTrapExpr" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "sitedCall" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "sitedCall" ((PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild) PWild PWild (PVar "orig")) (EVar "orig"))
(DFunDef false "sitedCall" ((PCon "Loc" PWild (PLit (LInt 1)) (PLit (LInt 0)) (PLit (LInt 1)) (PLit (LInt 0))) PWild PWild (PVar "orig")) (EVar "orig"))
(DFunDef false "sitedCall" ((PVar "loc") (PVar "fn") (PVar "args") PWild) (EApp (EApp (EVar "applyAll") (EApp (EApp (EVar "EApp") (EVar "fn")) (EApp (EVar "siteLiteral") (EVar "loc")))) (EVar "args")))
(DTypeSig false "applyAll" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "applyAll" ((PVar "f") (PList)) (EVar "f"))
(DFunDef false "applyAll" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "applyAll") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "rest")))
(DTypeSig false "siteLiteral" (TyFun (TyCon "Loc") (TyCon "Expr")))
(DFunDef false "siteLiteral" ((PCon "Loc" (PVar "f") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EApp (EApp (EVar "applyAll") (EApp (EVar "EVar") (EVar "siteSentinelName"))) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "f"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "line"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "col"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "endLine"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "endCol"))))))
(DTypeSig false "isPanicHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isPanicHead" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isPanicHead") (EVar "e")))
(DFunDef false "isPanicHead" ((PCon "EVar" (PLit (LString "panic")))) (EVar "True"))
(DFunDef false "isPanicHead" ((PCon "ERef" (PLit (LString "panic")) PWild)) (EVar "True"))
(DFunDef false "isPanicHead" ((PCon "EVarAt" (PLit (LString "panic")) (PCon "AGlobal"))) (EVar "True"))
(DFunDef false "isPanicHead" (PWild) (EVar "False"))
(DTypeSig false "indexTwins" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "indexTwins" ((PVar "names")) (EApp (EApp (EApp (EVar "indexTwinsGo") (EVar "names")) (EVar "indexTwinTable")) (EVar "omEmpty")))
(DTypeSig false "indexTwinTable" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "indexTwinTable" () (EListLit (ETuple (ELit (LString "core::Index|(Array a) Int a|")) (ELit (LString "arrayIndexAt"))) (ETuple (ELit (LString "core::Index|(List a) Int a|")) (ELit (LString "listIndexAt"))) (ETuple (ELit (LString "core::Index|String Int Char|")) (ELit (LString "stringIndexAt")))))
(DTypeSig true "indexTwinNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "indexTwinNames" () (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EApp (EVar "snd") (EVar "t"))))) (EVar "indexTwinTable")))
(DTypeSig false "indexTwinsGo" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "indexTwinsGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "indexTwinsGo" ((PVar "names") (PCons (PTuple (PVar "key") (PVar "twin")) (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EVar "preludeFunName") (EVar "names")) (EVar "twin")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "indexTwinsGo") (EVar "names")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "n")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "indexTwinsGo") (EVar "names")) (EVar "rest")) (EVar "acc")))))
(DTypeSig false "preludeFunName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "preludeFunName" ((PVar "names") (PVar "n")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (EVar "names")) (EApp (EVar "Some") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")) (EApp (EVar "Some") (EVar "n")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "topFunNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "topFunNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "topFunNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "topFunNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "topFunNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EVar "rest")) (EVar "acc")))
(DTypeSig true "noInlineFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "noInlineFnNames" ((PList)) (EListLit))
(DFunDef false "noInlineFnNames" ((PCons (PCon "DAttrib" (PVar "attrs") (PVar "d")) (PVar "rest"))) (EIf (EApp (EVar "hasNoInline") (EVar "attrs")) (EBinOp "++" (EApp (EVar "attribTargetName") (EVar "d")) (EApp (EVar "noInlineFnNames") (EVar "rest"))) (EApp (EVar "noInlineFnNames") (EBinOp "::" (EVar "d") (EVar "rest")))))
(DFunDef false "noInlineFnNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "noInlineFnNames") (EVar "rest")))
(DTypeSig false "hasNoInline" (TyFun (TyApp (TyCon "List") (TyCon "Attr")) (TyCon "Bool")))
(DFunDef false "hasNoInline" ((PList)) (EVar "False"))
(DFunDef false "hasNoInline" ((PCons (PCon "AttrNoInline") PWild)) (EVar "True"))
(DFunDef false "hasNoInline" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasNoInline") (EVar "rest")))
(DTypeSig false "attribTargetName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "attribTargetName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "attribTargetName") (EVar "d")))
(DFunDef false "attribTargetName" ((PCon "DTypeSig" PWild (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "attribTargetName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "attribTargetName" (PWild) (EListLit))
(DTypeSig false "indexTwinOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "indexTwinOf" ((PVar "facts") (PVar "twins") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "h"))) (EApp (EVar "go") (EVar "h"))) (clause ((PCon "EMethodAt" (PLit (LString "index")) PWild (PVar "ev"))) (EBlock (DoLet false false (PVar "evidence") (EFieldAccess (EVar "facts") "pfEvidence")) (DoExpr (EMatch (EApp (EApp (EVar "evMethodRoutesIn") (EVar "evidence")) (EVar "ev")) (arm (PTuple PWild PWild (PCon "RKey" (PVar "key") PWild PWild) PWild PWild) () (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "twins"))) (arm PWild () (EVar "None")))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "declBinders" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declBinders" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "implMethodBinders")) (EVar "methods")))
(DFunDef false "declBinders" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodBinders")) (EVar "methods")))
(DFunDef false "declBinders" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBinders") (EVar "d")))
(DFunDef false "declBinders" ((PVar "d")) (EBinOp "++" (EApp (EVar "localBoundNames") (EListLit (EVar "d"))) (EApp (EVar "localFunNames") (EVar "d"))))
(DTypeSig false "implMethodBinders" (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implMethodBinders" ((PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "body"))) (EApp (EVar "declBinders") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "noDeclLoc")) (EVar "noBinderId"))))
(DTypeSig false "ifaceMethodBinders" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodBinders" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (EApp (EVar "implMethodBinders") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "ps")) (EVar "body"))))))) (EVar "clauses")))
(DFunDef false "ifaceMethodBinders" (PWild) (EListLit))
(DTypeSig false "localFunNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localFunNames" ((PVar "d")) (EBlock (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EApp (EVar "mapProg") (EApp (EVar "noteLocalFuns") (EVar "acc"))) (EListLit (EVar "d")))) (DoExpr (EUnOp "!" (EVar "acc")))))
(DTypeSig false "noteLocalFuns" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "noteLocalFuns" ((PVar "acc") (PAs "e" (PCon "ELetGroup" (PVar "binds") PWild))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds")) (EUnOp "!" (EVar "acc"))))) (DoExpr (EVar "e"))))
(DFunDef false "noteLocalFuns" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "rewritePat" (TyFun (TyCon "RecOrders") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PRec" (PVar "name") (PVar "org") (PVar "recFields") PWild)) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "Some" (PVar "labels")) () (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "recPatForLabel") (EVar "fo")) (EVar "recFields"))) (EVar "labels")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "rewriteRecPatField") (EVar "fo"))) (EVar "recFields"))) (EVar "False")))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "args"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "h"))) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "t"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "ps"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "ps"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p"))))
(DFunDef false "rewritePat" (PWild (PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild)))) (EVar "p"))
(DTypeSig false "recPatForLabel" (TyFun (TyCon "RecOrders") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyCon "String") (TyCon "Pat")))))
(DFunDef false "recPatForLabel" ((PVar "fo") (PVar "recFields") (PVar "label")) (EMatch (EApp (EApp (EVar "findRecField") (EVar "label")) (EVar "recFields")) (arm (PCon "Some" (PCon "RecPatField" PWild (PVar "fl") PWild (PCon "Some" (PVar "sub")))) () (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "sub"))) (arm (PCon "Some" (PCon "RecPatField" PWild (PVar "fl") (PVar "bid") (PCon "None"))) () (EApp (EApp (EApp (EVar "PVar") (EVar "label")) (EVar "fl")) (EVar "bid"))) (arm (PCon "None") () (EVar "PWild"))))
(DTypeSig false "findRecField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "Option") (TyCon "RecPatField")))))
(DFunDef false "findRecField" (PWild (PList)) (EVar "None"))
(DFunDef false "findRecField" ((PVar "label") (PCons (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PVar "sub")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "l") (EVar "label")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EVar "sub"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "findRecField") (EVar "label")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "rewriteRecPatField" (TyFun (TyCon "RecOrders") (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "rewriteRecPatField" ((PVar "fo") (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PCon "Some" (PVar "sub")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "sub")))))
(DFunDef false "rewriteRecPatField" (PWild (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EVar "None")))
(DTypeSig false "rewriteProgramRecPats" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "rewriteProgramRecPats" ((PVar "fo0") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "fo") (EApp (EVar "recOrdersOf") (EVar "fo0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EApp (EVar "rewriteBindRP") (EVar "fo"))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EApp (EVar "rewriteImplRP") (EVar "fo"))) (EVar "implEntries"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "rewriteBindRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "rewriteBindRP" ((PVar "fo") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "rewriteClauseRP") (EVar "fo"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "rewriteClauseRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "rewriteClauseRP" ((PVar "fo") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DTypeSig false "rewriteImplRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "rewriteImplRP" ((PVar "fo") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "ps")) (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body")))))
(DFunDef false "rewriteImplRP" ((PVar "fo") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "ifaceId") (PVar "tag") (PVar "key") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceId")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "ps")) (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body")))))
(DTypeSig false "rewriteExprRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "rewriteExprRP" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "rewriteExprRP" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CApp" (PVar "f") (PVar "xs") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "f"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "xs"))) (EVar "site")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e1"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e2"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EVar "rewriteBindRP") (EVar "fo"))) (EVar "binds"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteArmRP") (EVar "fo"))) (EVar "arms"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PVar "arms2") (EApp (EApp (EVar "map") (EApp (EVar "rewriteArmRP") (EVar "fo"))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "scrut"))) (EVar "arms2")) (EApp (EApp (EVar "compileArmsC") (EApp (EVar "treeFailSite") (EVar "tree"))) (EVar "arms2"))))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "c"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "t"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "l"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "es"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "es"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EApp (EVar "normalizeRecordOrder") (EVar "fo")) (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CFieldAccess" (PVar "ex") (PVar "f") (PVar "n") PWild)) (EApp (EApp (EApp (EApp (EVar "stampFieldAccess") (EVar "fo")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "ex"))) (EVar "f")) (EVar "n")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "normalizeRecordUpdate") (EVar "fo")) (EVar "name")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "normalizeVariantUpdate") (EVar "fo")) (EVar "con")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "es"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "lo"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "lo"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "map") (EApp (EVar "rewriteStmtRP") (EVar "fo"))) (EVar "stmts"))))
(DFunDef false "rewriteExprRP" (PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "r") (PVar "ir") (PVar "mr")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "r")) (EVar "ir")) (EVar "mr"))))
(DFunDef false "rewriteExprRP" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DTypeSig false "rewriteArmRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "rewriteArmRP" ((PVar "fo") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteGuardRP") (EVar "fo"))) (EVar "guards"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteArmRP" ((PVar "fo") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteGuardRP") (EVar "fo"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "rewriteGuardRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "rewriteGuardRP" ((PVar "fo") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteGuardRP" ((PVar "fo") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DTypeSig false "rewriteStmtRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DTypeSig false "rewriteFieldRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "rewriteFieldRP" ((PVar "fo") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DData Private "RecOrders" () ((variant "RecOrders" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "recOrdersOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "RecOrders")))
(DFunDef false "recOrdersOf" ((PVar "fo")) (EBlock (DoLet false false (PVar "rev") (EApp (EVar "reverseL") (EVar "fo"))) (DoExpr (EApp (EApp (EVar "RecOrders") (EApp (EApp (EVar "omFromPairs") (EVar "rev")) (EVar "omEmpty"))) (EApp (EApp (EVar "recLabelOwners") (EVar "rev")) (EVar "omEmpty"))))))
(DTypeSig false "recLabelOwners" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recLabelOwners" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "recLabelOwners" ((PCons (PTuple (PVar "name") (PVar "labels")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "recLabelOwners") (EVar "rest")) (EApp (EApp (EApp (EVar "insertOwner") (ETuple (EVar "name") (EVar "labels"))) (EVar "labels")) (EVar "acc"))))
(DTypeSig false "insertOwner" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "insertOwner" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "insertOwner" ((PVar "owner") (PCons (PVar "l") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "insertOwner") (EVar "owner")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "l")) (EVar "owner")) (EVar "acc"))))
(DTypeSig false "recLabelsOf" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recLabelsOf" ((PCon "RecOrders" (PVar "byName") PWild) (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName")))
(DTypeSig false "recOwnerOfLabel" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recOwnerOfLabel" ((PCon "RecOrders" PWild (PVar "byLabel")) (PVar "label")) (EApp (EApp (EVar "omLookup") (EVar "label")) (EVar "byLabel")))
(DTypeSig false "resolveRecord" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "resolveRecord" ((PVar "fo") (PVar "name") (PVar "label")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "Some" (PVar "labels")) () (EIf (EApp (EApp (EVar "contains") (EVar "label")) (EVar "labels")) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "labels"))) (EApp (EApp (EVar "recOwnerOfLabel") (EVar "fo")) (EVar "label")))) (arm (PCon "None") () (EApp (EApp (EVar "recOwnerOfLabel") (EVar "fo")) (EVar "label")))))
(DTypeSig false "labelOrdinal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "labelOrdinal" ((PVar "label") (PVar "labels")) (EApp (EApp (EApp (EVar "labelOrdinalFrom") (ELit (LInt 0))) (EVar "label")) (EVar "labels")))
(DTypeSig false "labelOrdinalFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "labelOrdinalFrom" (PWild PWild (PList)) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "labelOrdinalFrom" ((PVar "i") (PVar "label") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EVar "l") (EVar "label")) (EVar "i") (EApp (EApp (EApp (EVar "labelOrdinalFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "label")) (EVar "rest"))))
(DTypeSig false "stampFieldAccess" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "CExpr"))))))
(DFunDef false "stampFieldAccess" ((PVar "fo") (PVar "ex") (PLit (LString "value")) (PVar "n")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "n")) (arm (PCon "Some" (PVar "labels")) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "value"))) (EVar "labels")))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (ELit (LString "value"))) (EVar "n")) (EApp (EApp (EVar "labelOrdinal") (ELit (LString "value"))) (EVar "labels")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (ELit (LString "value"))) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))))
(DFunDef false "stampFieldAccess" ((PVar "fo") (PVar "ex") (PVar "f") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "resolveRecord") (EVar "fo")) (EVar "n")) (EVar "f")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "labels"))) () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (EVar "f")) (EVar "name")) (EApp (EApp (EVar "labelOrdinal") (EVar "f")) (EVar "labels")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (EVar "f")) (EVar "n")) (EUnOp "-" (ELit (LInt 1)))))))
(DTypeSig false "normalizeRecordOrder" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr")))))
(DFunDef false "normalizeRecordOrder" ((PVar "fo") (PVar "name") (PVar "fields")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields"))) (arm (PCon "Some" (PVar "labels")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "map") (EVar "cFieldLabel")) (EVar "fields"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isPermutationOf") (EVar "written")) (EVar "labels"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields")) (EIf (EBinOp "==" (EVar "written") (EVar "labels")) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "stampField") (EVar "labels"))) (EVar "fields"))) (EApp (EApp (EVar "bindFieldTemps") (EVar "fields")) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "recTempField") (EVar "labels"))) (EVar "labels")))))))))))
(DTypeSig false "normalizeRecordUpdate" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "normalizeRecordUpdate" (PWild (PVar "name") (PVar "base") (PList)) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EListLit)))
(DFunDef false "normalizeRecordUpdate" ((PVar "fo") (PVar "name") (PVar "base") (PAs "fields" (PCons (PCon "CField" (PVar "k0") PWild PWild) PWild))) (EMatch (EApp (EApp (EApp (EVar "resolveRecord") (EVar "fo")) (EVar "name")) (EVar "k0")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EVar "fields"))) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "labels"))) () (EApp (EApp (EApp (EApp (EVar "stampUpdate") (EApp (EVar "CRecordUpdate") (EVar "rname"))) (EVar "labels")) (EVar "base")) (EVar "fields")))))
(DTypeSig false "normalizeVariantUpdate" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "normalizeVariantUpdate" ((PVar "fo") (PVar "con") (PVar "base") (PVar "fields")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "con")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base")) (EVar "fields"))) (arm (PCon "Some" (PVar "labels")) () (EApp (EApp (EApp (EApp (EVar "stampUpdate") (EApp (EVar "CVariantUpdate") (EVar "con"))) (EVar "labels")) (EVar "base")) (EVar "fields")))))
(DTypeSig false "stampUpdate" (TyFun (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "stampUpdate" ((PVar "mk") (PVar "labels") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "stamped") (EApp (EApp (EVar "map") (EApp (EVar "stampField") (EVar "labels"))) (EVar "fields"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "f")) (EBinOp "<" (EApp (EVar "cFieldOrdinal") (EVar "f")) (ELit (LInt 0))))) (EVar "stamped")) (EApp (EApp (EVar "mk") (EVar "base")) (EVar "fields")) (EIf (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "<" (EApp (EVar "cFieldOrdinal") (EVar "a")) (EApp (EVar "cFieldOrdinal") (EVar "b"))))) (EVar "stamped")) (EApp (EApp (EVar "mk") (EVar "base")) (EVar "stamped")) (EApp (EApp (EApp (EVar "bindUpdateTemps") (EVar "stamped")) (EApp (EApp (EVar "mk") (EApp (EApp (EVar "CVar") (EVar "updateBaseTemp")) (EVar "AGlobal"))) (EApp (EApp (EVar "map") (EVar "recTempFieldOf")) (EApp (EVar "sortByOrdinal") (EVar "stamped"))))) (EVar "base")))))))
(DTypeSig false "sortByOrdinal" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "CField"))))
(DFunDef false "sortByOrdinal" ((PVar "fs")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "cFieldOrdinal") (EVar "a"))) (EApp (EVar "cFieldOrdinal") (EVar "b"))))) (EVar "fs")))
(DTypeSig false "isPermutationOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "isPermutationOf" ((PVar "written") (PVar "labels")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "written")) (EApp (EVar "listLen") (EVar "labels"))) (EApp (EApp (EVar "allList") (ELam ((PVar "l")) (EApp (EApp (EVar "contains") (EVar "l")) (EVar "written")))) (EVar "labels"))))
(DTypeSig false "cFieldLabel" (TyFun (TyCon "CField") (TyCon "String")))
(DFunDef false "cFieldLabel" ((PCon "CField" (PVar "k") PWild PWild)) (EVar "k"))
(DTypeSig false "cFieldOrdinal" (TyFun (TyCon "CField") (TyCon "Int")))
(DFunDef false "cFieldOrdinal" ((PCon "CField" PWild (PVar "o") PWild)) (EVar "o"))
(DTypeSig false "stampField" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "stampField" ((PVar "labels") (PCon "CField" (PVar "k") PWild (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EApp (EApp (EVar "labelOrdinal") (EVar "k")) (EVar "labels"))) (EVar "e")))
(DTypeSig false "recTempName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "recTempName" ((PVar "label")) (EBinOp "++" (ELit (LString "$rf$")) (EVar "label")))
(DTypeSig false "updateBaseTemp" (TyCon "String"))
(DFunDef false "updateBaseTemp" () (ELit (LString "$rf$base")))
(DTypeSig false "recTempField" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "CField"))))
(DFunDef false "recTempField" ((PVar "labels") (PVar "label")) (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EApp (EApp (EVar "labelOrdinal") (EVar "label")) (EVar "labels"))) (EApp (EApp (EVar "CVar") (EApp (EVar "recTempName") (EVar "label"))) (EVar "AGlobal"))))
(DTypeSig false "recTempFieldOf" (TyFun (TyCon "CField") (TyCon "CField")))
(DFunDef false "recTempFieldOf" ((PCon "CField" (PVar "k") (PVar "o") PWild)) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "CVar") (EApp (EVar "recTempName") (EVar "k"))) (EVar "AGlobal"))))
(DTypeSig false "bindFieldTemps" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "bindFieldTemps" ((PList) (PVar "body")) (EVar "body"))
(DFunDef false "bindFieldTemps" ((PCons (PCon "CField" (PVar "k") PWild (PVar "ex")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "recTempName") (EVar "k"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "ex")) (EApp (EApp (EVar "bindFieldTemps") (EVar "rest")) (EVar "body"))))
(DTypeSig false "bindUpdateTemps" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "bindUpdateTemps" ((PVar "fields") (PVar "body") (PVar "base")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "updateBaseTemp")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "base")) (EApp (EApp (EVar "bindFieldTemps") (EVar "fields")) (EVar "body"))))
(DTypeSig false "compileArmsC" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))))
(DFunDef false "compileArmsC" ((PVar "site") (PVar "arms")) (EApp (EApp (EApp (EVar "compileTree") (EVar "site")) (EApp (EApp (EVar "map") (EVar "carmHasGuard")) (EVar "arms"))) (EApp (EApp (EVar "cInitialRows") (EVar "arms")) (ELit (LInt 0)))))
(DTypeSig false "carmHasGuard" (TyFun (TyCon "CArm") (TyCon "Bool")))
(DFunDef false "carmHasGuard" ((PCon "CArm" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DFunDef false "carmHasGuard" ((PCon "CArmAlt" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DTypeSig false "cInitialRows" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "cInitialRows" ((PList) PWild) (EListLit))
(DFunDef false "cInitialRows" ((PCons (PVar "arm") (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (EListLit (EApp (EVar "canonPat") (EApp (EVar "carmPat") (EVar "arm")))) (EVar "i")) (EApp (EApp (EVar "cInitialRows") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "carmPat" (TyFun (TyCon "CArm") (TyCon "Pat")))
(DFunDef false "carmPat" ((PCon "CArm" (PVar "pat") PWild PWild)) (EVar "pat"))
(DFunDef false "carmPat" ((PCon "CArmAlt" (PVar "pat") PWild PWild)) (EVar "pat"))
(DTypeSig true "lowerGroupsWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CBind")))))
(DFunDef false "lowerGroupsWith" ((PVar "facts") (PVar "prog")) (EApp (EApp (EVar "map") (EApp (EVar "refoldBind") (EVar "noLetCheck"))) (EApp (EApp (EVar "lowerGroupsRaw") (EVar "facts")) (EVar "prog"))))
(DTypeSig false "lowerGroupsRaw" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CBind")))))
(DFunDef false "lowerGroupsRaw" ((PVar "facts") (PVar "prog")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "groupOriginClauses") (EApp (EApp (EApp (EVar "funClausesOf") (EVar "facts")) (EApp (EApp (EVar "originsFor") (EVar "facts")) (EVar "prog"))) (EVar "prog")))))
(DTypeSig false "originsFor" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "SymbolOrigins"))))
(DFunDef false "originsFor" ((PVar "facts") (PVar "prog")) (EMatch (EFieldAccess (EVar "facts") "pfSymbolOrigins") (arm (PCon "Some" (PVar "origins")) () (EVar "origins")) (arm (PCon "None") () (EApp (EVar "singleProgramOrigins") (EVar "prog")))))
(DData Abstract "OriginClause" () ((variant "OriginClause" (ConPos (TyCon "SymbolOrigin") (TyCon "String") (TyCon "CClause") (TyCon "Loc") (TyCon "BinderId")))) ())
(DTypeSig false "groupOriginClauses" (TyFun (TyApp (TyCon "List") (TyCon "OriginClause")) (TyApp (TyCon "List") (TyTuple (TyCon "SymbolOrigin") (TyCon "CBind")))))
(DFunDef false "groupOriginClauses" ((PVar "clauses")) (EApp (EApp (EVar "map") (EVar "groupToBind")) (EApp (EVar "groupSortIndex") (EApp (EVar "groupRuns") (EApp (EVar "groupSortKey") (EApp (EApp (EVar "groupTag") (EVar "clauses")) (ELit (LInt 0))))))))
(DTypeSig false "groupTag" (TyFun (TyApp (TyCon "List") (TyCon "OriginClause")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))))))
(DFunDef false "groupTag" ((PList) PWild) (EListLit))
(DFunDef false "groupTag" ((PCons (PAs "row" (PCon "OriginClause" (PVar "origin") PWild PWild PWild PWild)) (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (ETuple (EApp (EVar "originKey") (EVar "origin")) (EVar "i")) (EVar "row")) (EApp (EApp (EVar "groupTag") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "lgSplit" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "lgSplit" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "lgSplit" ((PList (PVar "x"))) (ETuple (EListLit (EVar "x")) (EListLit)))
(DFunDef false "lgSplit" ((PCons (PVar "x") (PCons (PVar "y") (PVar "rest")))) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "lgSplit") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "x") (EVar "a")) (EBinOp "::" (EVar "y") (EVar "b"))))))
(DTypeSig false "groupSortKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause")))))
(DFunDef false "groupSortKey" ((PList)) (EListLit))
(DFunDef false "groupSortKey" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "groupSortKey" ((PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "lgSplit") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "groupMergeKey") (EApp (EVar "groupSortKey") (EVar "a"))) (EApp (EVar "groupSortKey") (EVar "b"))))))
(DTypeSig false "groupMergeKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))))))
(DFunDef false "groupMergeKey" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "groupMergeKey" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "groupMergeKey" ((PCons (PAs "x" (PTuple (PTuple (PVar "k") (PVar "i")) PWild)) (PVar "xs")) (PCons (PAs "y" (PTuple (PTuple (PVar "l") (PVar "j")) PWild)) (PVar "ys"))) (EMatch (EApp (EApp (EVar "stringCompare") (EVar "k")) (EVar "l")) (arm (PCon "Lt") () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "groupMergeKey") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys"))))) (arm (PCon "Gt") () (EBinOp "::" (EVar "y") (EApp (EApp (EVar "groupMergeKey") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))) (arm (PCon "Eq") () (EIf (EBinOp "<=" (EVar "i") (EVar "j")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "groupMergeKey") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "groupMergeKey") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))))))
(DTypeSig false "groupRuns" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause"))))))
(DFunDef false "groupRuns" ((PList)) (EListLit))
(DFunDef false "groupRuns" ((PCons (PTuple (PTuple (PVar "key") (PVar "i")) (PVar "row")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rows") (PVar "others")) (EApp (EApp (EVar "groupSpan") (EVar "key")) (EVar "rest"))) (DoExpr (EBinOp "::" (ETuple (EVar "i") (EBinOp "::" (EVar "row") (EVar "rows"))) (EApp (EVar "groupRuns") (EVar "others"))))))
(DTypeSig false "groupSpan" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyTuple (TyApp (TyCon "List") (TyCon "OriginClause")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause")))))))
(DFunDef false "groupSpan" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "groupSpan" ((PVar "key") (PCons (PAs "row" (PTuple (PTuple (PVar "next") PWild) (PVar "clause"))) (PVar "rest"))) (EIf (EBinOp "==" (EVar "key") (EVar "next")) (EBlock (DoLet false false (PTuple (PVar "rows") (PVar "others")) (EApp (EApp (EVar "groupSpan") (EVar "key")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "clause") (EVar "rows")) (EVar "others")))) (ETuple (EListLit) (EBinOp "::" (EVar "row") (EVar "rest")))))
(DTypeSig false "groupSortIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause"))))))
(DFunDef false "groupSortIndex" ((PList)) (EListLit))
(DFunDef false "groupSortIndex" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "groupSortIndex" ((PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "lgSplit") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "groupMergeIndex") (EApp (EVar "groupSortIndex") (EVar "a"))) (EApp (EVar "groupSortIndex") (EVar "b"))))))
(DTypeSig false "groupMergeIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause")))))))
(DFunDef false "groupMergeIndex" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "groupMergeIndex" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "groupMergeIndex" ((PCons (PAs "x" (PTuple (PVar "i") PWild)) (PVar "xs")) (PCons (PAs "y" (PTuple (PVar "j") PWild)) (PVar "ys"))) (EIf (EBinOp "<=" (EVar "i") (EVar "j")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "groupMergeIndex") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "groupMergeIndex") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "groupToBind" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause"))) (TyTuple (TyCon "SymbolOrigin") (TyCon "CBind"))))
(DFunDef false "groupToBind" ((PTuple PWild (PCons (PAs "first" (PCon "OriginClause" (PVar "origin") (PVar "name") PWild (PVar "site") (PVar "bid"))) (PVar "rows")))) (ETuple (EVar "origin") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (EVar "clauseOf")) (EBinOp "::" (EVar "first") (EVar "rows")))) (EVar "site")) (EVar "bid"))))
(DFunDef false "groupToBind" (PWild) (EApp (EVar "panic") (ELit (LString "symbol origin: empty clause group"))))
(DTypeSig false "clauseOf" (TyFun (TyCon "OriginClause") (TyCon "CClause")))
(DFunDef false "clauseOf" ((PCon "OriginClause" PWild PWild (PVar "clause") PWild PWild)) (EVar "clause"))
(DTypeSig true "ifaceImplHeadTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "ifaceImplHeadTable" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "ifaceImplHeadEntries")) (EVar "prog")))
(DTypeSig false "ifaceImplHeadEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "ifaceImplHeadEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceImplHeadEntries") (EVar "d")))
(DFunDef false "ifaceImplHeadEntries" ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs"))) true)) (EListLit (ETuple (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName")) (EVar "ifaceName") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs"))) (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None")))))
(DFunDef false "ifaceImplHeadEntries" (PWild) (EListLit))
(DTypeSig true "stampImplSymbols" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampImplSymbols" ((PVar "pins") (PVar "program")) (EApp (EApp (EApp (EVar "stampImplSymbolsWith") (EVar "False")) (EVar "pins")) (EVar "program")))
(DTypeSig false "stampImplSymbolsWith" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "stampImplSymbolsWith" ((PVar "byKey") (PVar "pins") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EVar "implEntryRow")) (EVar "impls"))) (DoLet false false (PVar "collide") (EIf (EVar "byKey") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "tag") PWild)) (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag")))) (EVar "rows"))) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rows")) (EVar "omEmpty")) (EVar "omEmpty")))) (DoLet false false (PVar "pinned") (EApp (EApp (EVar "pinTable") (EVar "pins")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "stampEntry") (EVar "collide")) (EVar "pinned"))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "implEntryRow" (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))
(DFunDef false "implEntryRow" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplTagged" (PVar "tag") (PVar "key") PWild PWild PWild PWild PWild))) (ETuple (EVar "m") (EVar "tag") (EVar "key")))
(DFunDef false "implEntryRow" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplDefault" PWild (PVar "tag") (PVar "key") PWild PWild PWild PWild))) (ETuple (EVar "m") (EVar "tag") (EVar "key")))
(DTypeSig false "pinTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "pinTable" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "pinTable" ((PCons (PTuple (PVar "m") (PVar "key") (PVar "tag")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "pinTable") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "key"))) (EVar "tag")) (EVar "acc"))))
(DTypeSig false "stampEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))))
(DFunDef false "stampEntry" ((PVar "collide") (PVar "pinned") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") PWild (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EApp (EApp (EApp (EApp (EVar "implSymTagFor") (EVar "collide")) (EVar "pinned")) (EVar "m")) (EVar "tag")) (EVar "key"))) (ELit (LString ""))) (ELit (LString "")))) (EVar "pos")) (EVar "pats")) (EVar "body"))))
(DFunDef false "stampEntry" ((PVar "collide") (PVar "pinned") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") PWild (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EApp (EApp (EApp (EApp (EVar "implSymTagFor") (EVar "collide")) (EVar "pinned")) (EVar "m")) (EVar "tag")) (EVar "key"))) (EApp (EVar "injectiveIdent") (EVar "w"))) (EApp (EVar "injectiveIdent") (EVar "key")))) (EVar "pos")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "implSymTagFor" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "implSymTagFor" ((PVar "collide") (PVar "pinned") (PVar "method") (PVar "tag") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "implHeadKey") (EVar "method")) (EVar "key"))) (EVar "pinned")) (arm (PCon "Some" (PVar "pinnedTag")) () (EVar "pinnedTag")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "implSymTagOf") (EVar "collide")) (EVar "method")) (EVar "tag")) (EVar "key")))))
(DTypeSig false "implSymTagOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "implSymTagOf" ((PVar "collide") (PVar "method") (PVar "tag") (PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "implHeadKey") (EVar "method")) (EVar "tag"))) (EVar "collide")) (EApp (EVar "injectiveIdent") (EVar "key")) (EApp (EVar "injectiveIdent") (EVar "tag"))))
(DTypeSig false "collidingHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "collidingHeads" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "collidingHeads" ((PCons (PTuple (PVar "m") (PVar "tag") (PVar "key")) (PVar "rest")) (PVar "firstKey") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (EVar "firstKey")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (EVar "key")) (EVar "firstKey"))) (EVar "acc"))) (arm (PCon "Some" (PVar "k0")) () (EIf (EBinOp "==" (EVar "k0") (EVar "key")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EVar "firstKey")) (EVar "acc")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EVar "firstKey")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (ELit LUnit)) (EVar "acc")))))))
(DTypeSig false "implHeadKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implHeadKey" ((PVar "m") (PVar "tag")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))))
(DTypeSig true "lowerImplsWithFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))))))
(DFunDef false "lowerImplsWithFacts" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dispositions") (PVar "prog")) (EApp (EApp (EVar "map") (EApp (EVar "refoldImpl") (EVar "noLetCheck"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplsRaw") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "dispositions")) (ELam (PWild) (EVar "True"))) (EVar "prog"))))
(DTypeSig false "heirsOf" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "heirsOf" ((PVar "linked") (PVar "prog")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "declaredInstanceWords") (EVar "prog"))) (DoExpr (ELam ((PVar "word")) (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "own"))))) (EBlock (DoLet false false (PVar "owned") (EApp (EVar "linkedInstanceKeys") (EVar "linked"))) (DoExpr (ELam ((PVar "word")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "owned"))))))))
(DTypeSig false "declaredInstanceWords" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "declaredInstanceWords" ((PVar "prog")) (ELetGroup ((lgb "wordOf" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "wordOf") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs"))) true)) (EListLit (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None")))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "wordOf")) (EVar "prog"))) (EVar "omEmpty"))))
(DTypeSig false "lowerImplsRaw" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))
(DFunDef false "lowerImplsRaw" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dispositions") (PVar "heir") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerDeclImpl") (EVar "facts")) (EApp (EVar "positionsIndex") (EVar "disp"))) (EVar "reqCounts")) (EVar "arities")) (EVar "dispositions")) (EVar "heir"))) (EVar "prog")))
(DTypeSig false "linkedInstanceKeys" (TyFun (TyCon "LinkedRows") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "linkedInstanceKeys" ((PVar "linked")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "LinkedInstance")) (EFieldAccess (EVar "i") "liKey")))) (EFieldAccess (EVar "linked") "linkedInstances"))) (EVar "omEmpty")))
(DData Private "PositionsIndex" () ((variant "PositionsIndex" (ConNamed (field "pxIdentity" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "pxSpelling" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))))) ())
(DTypeSig false "positionsIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyCon "PositionsIndex")))
(DFunDef false "positionsIndex" ((PVar "rows")) (EApp (EApp (EVar "positionsIndexGo") (EVar "rows")) (EApp (EApp (EVar "PositionsIndex") (EVar "omEmpty")) (EVar "omEmpty"))))
(DTypeSig false "positionsIndexGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "PositionsIndex") (TyCon "PositionsIndex"))))
(DFunDef false "positionsIndexGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "positionsIndexGo" ((PCons (PTuple (PTuple (PVar "ident") (PVar "iface") (PVar "m")) (PVar "p")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "positionsIndexGo") (EVar "rest")) (EApp (EApp (EVar "PositionsIndex") (EIf (EBinOp "==" (EVar "ident") (ELit (LString ""))) (EFieldAccess (EVar "acc") "pxIdentity") (EApp (EApp (EApp (EVar "insertFirst") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ident"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EVar "p")) (EFieldAccess (EVar "acc") "pxIdentity")))) (EApp (EApp (EApp (EVar "insertFirst") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EVar "p")) (EFieldAccess (EVar "acc") "pxSpelling")))))
(DTypeSig false "insertFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "insertFirst" ((PVar "k") (PVar "p") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m")) (arm (PCon "Some" PWild) () (EVar "m")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "p")) (EVar "m")))))
(DTypeSig false "positionsOf" (TyFun (TyCon "PositionsIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "positionsOf" ((PVar "ix") (PVar "ident") (PVar "iface") (PVar "m")) (EMatch (EIf (EBinOp "==" (EVar "ident") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "omLookup") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ident"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EFieldAccess (EVar "ix") "pxIdentity"))) (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EListLit (ELit (LInt 0)))) (EApp (EApp (EVar "omLookup") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EFieldAccess (EVar "ix") "pxSpelling"))))))
(DTypeSig false "lowerDeclImpl" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "PositionsIndex") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))
(DFunDef false "lowerDeclImpl" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dt") (PVar "heir") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs")) (rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplMethod") (EVar "facts")) (EVar "disp")) (EVar "arities")) (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs"))) (EVar "methods"))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EMatch (EVar "dt") (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerInheritedDefault") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "t")) (EVar "heir")) (EVar "o")) (EVar "ifaceName"))) (EVar "methods"))) (arm (PCon "None") () (EListLit)))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "lowerImplMethod" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "PositionsIndex") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))
(DFunDef false "lowerImplMethod" ((PVar "facts") (PVar "disp") (PVar "arities") (PVar "o") (PVar "ifaceName") (PVar "typeArgs") (PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs")))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None"))) (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "positionsOf") (EVar "disp")) (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "clause")) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "mname")) (EApp (EVar "tyvarsInArgs") (EVar "typeArgs"))) (EApp (EApp (EApp (EApp (EVar "declaredArityOr") (EVar "arities")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "mname")) (EApp (EVar "fst") (EVar "clause")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "noImplSym")) (EVar "positions")) (EApp (EVar "fst") (EVar "clause"))) (EApp (EVar "snd") (EVar "clause")))))) (EApp (EApp (EApp (EVar "lowerOrClause") (EVar "facts")) (EVar "pats")) (EVar "body"))))))
(DTypeSig false "lowerInheritedDefault" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "PositionsIndex") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "DispositionTable") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))))
(DFunDef false "lowerInheritedDefault" (PWild PWild PWild PWild PWild PWild PWild PWild (PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
(DFunDef false "lowerInheritedDefault" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dt") (PVar "heir") (PVar "o") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerDefaultClause") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "dt")) (EVar "heir")) (EVar "o")) (EVar "ifaceName")) (EVar "mname")) (EVar "pats")) (EVar "body")))))) (EVar "clauses")))
(DTypeSig false "lowerDefaultClause" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "PositionsIndex") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "DispositionTable") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))))))
(DFunDef false "lowerDefaultClause" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dt") (PVar "heir") (PVar "o") (PVar "ifaceName") (PVar "mname") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "ifaceWord") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (DoLet false false (PVar "heirs") (EApp (EApp (EVar "filter") (ELam ((PVar "shape")) (EApp (EVar "heir") (EFieldAccess (EVar "shape") "isWord")))) (EApp (EApp (EApp (EVar "inheritorsOf") (EVar "ifaceWord")) (EVar "mname")) (EVar "dt")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "heirs")) (EListLit) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "positionsOf") (EVar "disp")) (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname"))) (DoLet false false (PVar "nMethodDicts") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoLet false false (PVar "receiver") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$dict_")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nMethodDicts")))) (ELit (LString "")))) (DoLet false false (PVar "clauses") (EApp (EApp (EApp (EVar "lowerErasedClause") (EVar "facts")) (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EBinOp "++" (EApp (EApp (EVar "drop") (EVar "nMethodDicts")) (EVar "pats")) (EApp (EVar "lamParams") (EVar "body"))))) (EApp (EVar "underLam") (EVar "body")))) (DoLet false false (PVar "spec") (ELam ((PVar "shape")) (ERecordCreate "DefaultRow" ((fa "drSelf" (EApp (EVar "defaultReceiverDict") (EVar "mname"))) (fa "drReceiver" (EVar "receiver")) (fa "drIface" (EVar "ifaceWord")) (fa "drWord" (EFieldAccess (EVar "shape") "isWord")) (fa "drSupers" (EApp (EApp (EApp (EVar "receiverFields") (EVar "receiver")) (ELit (LInt 0))) (EApp (EApp (EVar "ifaceSuperCount") (EVar "ifaceWord")) (EVar "dt")))) (fa "drReqs" (EApp (EApp (EApp (EVar "receiverFields") (EVar "receiver")) (EApp (EApp (EVar "ifaceSuperCount") (EVar "ifaceWord")) (EVar "dt"))) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "shape") "isWord")) (EVar "reqCounts"))))))))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "clause")) (EBlock (DoLet false false (PVar "params") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "take") (EVar "nMethodDicts")) (EVar "pats")) (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "receiver")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))) (EApp (EVar "fst") (EVar "clause")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "shape")) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "mname")) (EApp (EVar "tyvarsInArgs") (EFieldAccess (EVar "shape") "isTys"))) (EApp (EApp (EApp (EApp (EVar "declaredArityOr") (EVar "arities")) (EVar "ifaceWord")) (EVar "mname")) (EVar "params"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceWord")) (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EFieldAccess (EVar "shape") "isTys")))) (EFieldAccess (EVar "shape") "isWord")) (EVar "noImplSym")) (EVar "positions")) (EVar "params")) (EApp (EApp (EVar "specializeRow") (EApp (EVar "spec") (EVar "shape"))) (EApp (EVar "snd") (EVar "clause"))))))) (EVar "heirs")))))) (EVar "clauses"))))))))
(DTypeSig false "orDefaultParams" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "orDefaultParams" ((PVar "facts") (PVar "rawPats") (PVar "body")) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "rawPats"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "patHasOr")) (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "orTested") (EVar "facts")) (EVar "pats")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))) (EListLit)) (ETuple (EVar "pats") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body")))))))
(DTypeSig false "orTested" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))))
(DFunDef false "orTested" ((PVar "facts") (PVar "pats") (PVar "body") (PVar "tail")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "scrut") (PVar "pat")) (EApp (EVar "orParams") (EVar "pats"))) (DoExpr (ETuple (EVar "params") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "orDecision") (EVar "facts")) (EApp (EVar "NoArm") (EVar "noDeclLoc"))) (EVar "scrut")) (EVar "pat")) (EVar "body")) (EVar "tail"))))))
(DData Private "DefaultRow" () ((variant "DefaultRow" (ConNamed (field "drSelf" (TyCon "String")) (field "drReceiver" (TyCon "String")) (field "drIface" (TyCon "String")) (field "drWord" (TyCon "String")) (field "drSupers" (TyApp (TyCon "List") (TyCon "Route"))) (field "drReqs" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DTypeSig false "receiverFields" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Route"))))))
(DFunDef false "receiverFields" ((PVar "recv") (PVar "from") (PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "RProj") (EApp (EVar "RDict") (EVar "recv"))) (EListLit (EVar "i"))))) (EApp (EApp (EVar "range") (EVar "from")) (EBinOp "+" (EVar "from") (EVar "n")))))
(DTypeSig false "specializeRow" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "iface") (EFieldAccess (EVar "row") "drIface")) (EApp (EApp (EVar "isReceiverRoute") (EVar "row")) (EVar "route"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EApp (EApp (EApp (EVar "RKey") (EFieldAccess (EVar "row") "drWord")) (EListLit)) (EFieldAccess (EVar "row") "drSupers"))) (EFieldAccess (EVar "row") "drReqs")) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "methRoutes")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EApp (EApp (EVar "renameReceiver") (EVar "row")) (EVar "route"))) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "implRoutes"))) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "methRoutes"))))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "routes"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CVar" (PVar "x") (PVar "addr"))) (EIf (EBinOp "==" (EVar "x") (EFieldAccess (EVar "row") "drSelf")) (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "row") "drReceiver")) (EVar "addr")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr"))))
(DFunDef false "specializeRow" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CApp" (PVar "f") (PVar "xs") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "f"))) (EApp (EApp (EVar "map") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "xs"))) (EVar "site")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "body"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e1"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e2"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EVar "specializeBind") (EVar "row"))) (EVar "binds"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "body"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "specializeArm") (EVar "row"))) (EVar "arms"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "specializeArm") (EVar "row"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "c"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "t"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "l"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "es"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "es"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "specializeField") (EVar "row"))) (EVar "fields"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CFieldAccess" (PVar "ex") (PVar "f") (PVar "n") (PVar "o"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "ex"))) (EVar "f")) (EVar "n")) (EVar "o")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "specializeField") (EVar "row"))) (EVar "fields"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "specializeField") (EVar "row"))) (EVar "fields"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "es"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "lo"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "lo"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "map") (EApp (EVar "specializeStmt") (EVar "row"))) (EVar "stmts"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DTypeSig false "specializeBind" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "specializeBind" ((PVar "row") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "specializeClause") (EVar "row"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "specializeClause" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "specializeClause" ((PVar "row") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "body"))))
(DTypeSig false "specializeArm" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "specializeArm" ((PVar "row") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EVar "map") (EApp (EVar "specializeGuard") (EVar "row"))) (EVar "guards"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "body"))))
(DFunDef false "specializeArm" ((PVar "row") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EApp (EVar "map") (EApp (EVar "specializeGuard") (EVar "row"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "specializeGuard" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "specializeGuard" ((PVar "row") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DFunDef false "specializeGuard" ((PVar "row") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DTypeSig false "specializeStmt" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "specializeStmt" ((PVar "row") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DFunDef false "specializeStmt" ((PVar "row") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EVar "pat")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DFunDef false "specializeStmt" ((PVar "row") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DTypeSig false "specializeField" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "specializeField" ((PVar "row") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DTypeSig false "isReceiverRoute" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "Route") (TyCon "Bool"))))
(DFunDef false "isReceiverRoute" ((PVar "row") (PCon "RDict" (PVar "d"))) (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")))
(DFunDef false "isReceiverRoute" ((PVar "row") (PCon "RDictFwd" (PVar "d"))) (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")))
(DFunDef false "isReceiverRoute" (PWild PWild) (EVar "False"))
(DTypeSig false "renameReceiver" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "renameReceiver" ((PVar "row") (PCon "RDict" (PVar "d"))) (EApp (EVar "RDict") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")) (EFieldAccess (EVar "row") "drReceiver") (EVar "d"))))
(DFunDef false "renameReceiver" ((PVar "row") (PCon "RDictFwd" (PVar "d"))) (EApp (EVar "RDictFwd") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")) (EFieldAccess (EVar "row") "drReceiver") (EVar "d"))))
(DFunDef false "renameReceiver" ((PVar "row") (PCon "RKey" (PVar "k") (PVar "reqs") (PVar "sups"))) (EApp (EApp (EApp (EVar "RKey") (EVar "k")) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "reqs"))) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "sups"))))
(DFunDef false "renameReceiver" ((PVar "row") (PCon "RProj" (PVar "r") (PVar "path"))) (EApp (EApp (EVar "RProj") (EApp (EApp (EVar "renameReceiver") (EVar "row")) (EVar "r"))) (EVar "path")))
(DFunDef false "renameReceiver" (PWild (PCon "RNone")) (EVar "RNone"))
(DFunDef false "renameReceiver" (PWild (PCon "RScalar" (PVar "t"))) (EApp (EVar "RScalar") (EVar "t")))
(DTypeSig true "instanceReqCounts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "instanceReqCounts" ((PVar "decls")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "decls")) (EVar "omEmpty")))
(DTypeSig false "instanceReqCountsGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "instanceReqCountsGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "instanceReqCountsGo" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "instanceReqCountsGo" ((PCons (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "implOrigin")) (EVar "iface")) (EVar "tys")) (EVar "None"))) (EApp (EVar "listLen") (EVar "reqs"))) (EVar "acc"))))
(DFunDef false "instanceReqCountsGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "lamParams" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "lamParams" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "lamParams") (EVar "e")))
(DFunDef false "lamParams" ((PCon "ELam" (PVar "ps") PWild)) (EVar "ps"))
(DFunDef false "lamParams" (PWild) (EListLit))
(DTypeSig false "underLam" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "underLam" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "underLam") (EVar "e")))
(DFunDef false "underLam" ((PCon "ELam" PWild (PVar "b"))) (EVar "b"))
(DFunDef false "underLam" ((PVar "e")) (EVar "e"))
(DTypeSig true "declaredMethodArities" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "declaredMethodArities" ((PVar "prog")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "declaredArityRow")) (EApp (EVar "methodIfaceTable") (EVar "prog")))) (EVar "omEmpty")))
(DTypeSig false "declaredArityRow" (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))) (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "declaredArityRow" ((PTuple (PVar "mname") (PTuple PWild (PVar "ifaceWord") (PVar "arity")))) (ETuple (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname")) (EVar "arity")))
(DTypeSig false "declaredArityOr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "declaredArityOr" ((PVar "arities") (PVar "ifaceWord") (PVar "mname") (PVar "pats")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname"))) (EVar "arities")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBinOp "-" (EApp (EVar "listLen") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))))
(DTypeSig false "methodResultFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MethodResultFact"))))
(DFunDef false "methodResultFacts" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodResultFacts")) (EVar "prog")))
(DTypeSig false "ifaceMethodResultFacts" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "MethodResultFact"))))
(DFunDef false "ifaceMethodResultFacts" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodResultFacts") (EVar "d")))
(DFunDef false "ifaceMethodResultFacts" ((PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None) (rf "typarams" None) (rf "methods" None)) true)) (EApp (EApp (EVar "map") (EApp (EApp (EVar "methodResultFact") (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "typarams"))) (EVar "methods")))
(DFunDef false "ifaceMethodResultFacts" (PWild) (EListLit))
(DTypeSig false "methodResultFact" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyCon "MethodResultFact")))))
(DFunDef false "methodResultFact" ((PVar "iface") (PVar "params") (PCon "IfaceMethod" (PVar "method") (PVar "ty") PWild PWild)) (ERecordCreate "MethodResultFact" ((fa "iface" (EVar "iface")) (fa "method" (EVar "method")) (fa "returnsHead" (EApp (EApp (EVar "tyMentionsParams") (EApp (EVar "methodResultTy") (EVar "ty"))) (EApp (EVar "headParamOnly") (EVar "params")))) (fa "callbackPositions" (EApp (EApp (EApp (EVar "selfFnPositions") (ELit (LInt 0))) (EApp (EVar "methodArgTys") (EVar "ty"))) (EVar "params"))) (fa "valueArity" (EApp (EVar "listLen") (EApp (EVar "methodArgTys") (EVar "ty")))))))
(DTypeSig false "headParamOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "headParamOnly" ((PList)) (EListLit))
(DFunDef false "headParamOnly" ((PCons (PVar "p") PWild)) (EListLit (EVar "p")))
(DTypeSig false "methodResultTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "methodResultTy" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "methodResultTy") (EVar "b")))
(DFunDef false "methodResultTy" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PVar "t")) (EVar "t"))
(DTypeSig false "tyMentionsParams" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tyMentionsParams" ((PCon "TyVar" (PVar "n")) (PVar "params")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PRec "TyCon" ((rf "tyConName" PWild)) false) PWild) (EVar "False"))
(DFunDef false "tyMentionsParams" ((PCon "TyApp" (PVar "a") (PVar "b")) (PVar "params")) (EBinOp "||" (EApp (EApp (EVar "tyMentionsParams") (EVar "a")) (EVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "b")) (EVar "params"))))
(DFunDef false "tyMentionsParams" ((PCon "TyFun" (PVar "a") (PVar "b")) (PVar "params")) (EBinOp "||" (EApp (EApp (EVar "tyMentionsParams") (EVar "a")) (EVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "b")) (EVar "params"))))
(DFunDef false "tyMentionsParams" ((PCon "TyTuple" (PVar "ts")) (PVar "params")) (EApp (EApp (EVar "anyList") (ELam ((PVar "t")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))) (EVar "ts")))
(DFunDef false "tyMentionsParams" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyRow" PWild (PVar "tail") PWild) (PVar "params")) (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EApp (EVar "contains") (EVar "v")) (EVar "params")))) (EVar "tail")))
(DFunDef false "tyMentionsParams" ((PCon "TyAuth" PWild PWild) PWild) (EVar "False"))
(DFunDef false "tyMentionsParams" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyNamed" PWild (PVar "t") PWild) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyQual" (PVar "t") PWild PWild) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DTypeSig false "methodArgTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "methodArgTys" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodArgTys") (EVar "t")))
(DFunDef false "methodArgTys" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodArgTys") (EVar "t")))
(DFunDef false "methodArgTys" ((PCon "TyFun" (PCon "TyNamed" PWild (PVar "a") PWild) (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgTys") (EVar "b"))))
(DFunDef false "methodArgTys" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgTys") (EVar "b"))))
(DFunDef false "methodArgTys" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "methodIfaceTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))))))
(DFunDef false "methodIfaceTable" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodArityEntries")) (EVar "prog")))
(DTypeSig false "ifaceMethodArityEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))))))
(DFunDef false "ifaceMethodArityEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodArityEntries") (EVar "d")))
(DFunDef false "ifaceMethodArityEntries" ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "ifaceMethodArityEntry") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "m")))) (EVar "methods")))
(DFunDef false "ifaceMethodArityEntries" (PWild) (EListLit))
(DTypeSig false "ifaceMethodArityEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")))))))
(DFunDef false "ifaceMethodArityEntry" ((PVar "ifaceWord") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (ETuple (EVar "mname") (ETuple (EVar "ifaceName") (EVar "ifaceWord") (EApp (EVar "listLen") (EApp (EVar "methodArgTys") (EVar "mty"))))))
(DTypeSig false "methodContextSlotCounts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "methodContextSlotCounts" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "methodContextRows")) (EVar "prog")))
(DTypeSig false "methodContextRows" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "methodContextRows" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "methodContextRows") (EVar "d")))
(DFunDef false "methodContextRows" ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "methodContextRow") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "m")))) (EVar "methods")))
(DFunDef false "methodContextRows" (PWild) (EListLit))
(DTypeSig false "methodContextRow" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "methodContextRow" ((PVar "ifaceWord") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (EMatch (EApp (EVar "listLen") (EApp (EVar "methodLevelConstraints") (EVar "mty"))) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname")) (EVar "n"))))))
(DTypeSig true "ctorFieldTypeNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorFieldTypeNames" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "ctorFieldTypeEntries")) (EVar "prog")))
(DTypeSig false "ctorFieldTypeEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorFieldTypeEntries" ((PRec "DData" ((rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EVar "map") (EVar "variantFieldTypeEntry")) (EVar "variants")))
(DFunDef false "ctorFieldTypeEntries" ((PRec "DNewtype" ((rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fieldTy"))) false)) (EListLit (ETuple (EVar "con") (EListLit (EApp (EVar "tyHeadName") (EVar "fieldTy"))))))
(DFunDef false "ctorFieldTypeEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ctorFieldTypeEntries") (EVar "d")))
(DFunDef false "ctorFieldTypeEntries" (PWild) (EListLit))
(DTypeSig false "variantFieldTypeEntry" (TyFun (TyCon "Variant") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "variantFieldTypeEntry" ((PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (ETuple (EVar "name") (EApp (EApp (EVar "map") (EVar "tyHeadName")) (EVar "tys"))))
(DFunDef false "variantFieldTypeEntry" ((PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") PWild))) (ETuple (EVar "name") (EApp (EApp (EVar "map") (EVar "fieldTyHeadName")) (EVar "fields"))))
(DTypeSig false "fieldTyHeadName" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldTyHeadName" ((PCon "Field" PWild (PVar "ty"))) (EApp (EVar "tyHeadName") (EVar "ty")))
(DTypeSig false "tyHeadName" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "tyHeadName" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EVar "n"))
(DFunDef false "tyHeadName" ((PCon "TyVar" (PVar "n"))) (EVar "n"))
(DFunDef false "tyHeadName" ((PCon "TyApp" (PVar "a") PWild)) (EApp (EVar "tyHeadName") (EVar "a")))
(DFunDef false "tyHeadName" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" (PWild) (ELit (LString "")))
(DTypeSig true "stampDeclaredSignatures" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampDeclaredSignatures" ((PVar "decls") (PAs "prog" (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "sigs") (EApp (EVar "declaredScalarSigs") (EVar "decls"))) (DoLet false false (PVar "edits") (EApp (EVar "BM.fromList") (EApp (EApp (EVar "flatMap") (EApp (EVar "bindSigEdits") (EVar "sigs"))) (EVar "groups")))) (DoExpr (EApp (EApp (EVar "withBinderRows") (EApp (EApp (EVar "map") (EApp (EVar "applyRowEdit") (EVar "edits"))) (EFieldAccess (EVar "facts") "factBinders"))) (EVar "prog")))))
(DData Private "RowEdit" () ((variant "RowEdit" (ConPos (TyApp (TyCon "Option") (TyCon "RuntimeType")) (TyApp (TyCon "Option") (TyCon "RuntimeType"))))) ())
(DTypeSig false "declaredScalarSigs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyApp (TyCon "Option") (TyCon "RuntimeType"))))))
(DFunDef false "declaredScalarSigs" ((PVar "decls")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "flatMap") (EVar "declaredScalarSig")) (EVar "decls")))) (EVar "omEmpty")))
(DTypeSig false "declaredScalarSig" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyApp (TyCon "Option") (TyCon "RuntimeType")))))))
(DFunDef false "declaredScalarSig" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild)) (EListLit (ETuple (EVar "name") (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EVar "scalarHeadType") (EApp (EVar "tyHeadName") (EVar "t"))))) (EApp (EVar "methodArgTys") (EVar "ty"))) (EApp (EVar "scalarHeadType") (EApp (EVar "tyHeadName") (EApp (EVar "methodRetTy") (EVar "ty"))))))))
(DFunDef false "declaredScalarSig" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaredScalarSig") (EVar "inner")))
(DFunDef false "declaredScalarSig" (PWild) (EListLit))
(DTypeSig false "scalarHeadType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RuntimeType"))))
(DFunDef false "scalarHeadType" ((PLit (LString "Int"))) (EApp (EVar "Some") (EVar "RTInt")))
(DFunDef false "scalarHeadType" ((PLit (LString "Float"))) (EApp (EVar "Some") (EVar "RTFloat")))
(DFunDef false "scalarHeadType" ((PLit (LString "Bool"))) (EApp (EVar "Some") (EVar "RTBool")))
(DFunDef false "scalarHeadType" ((PLit (LString "Char"))) (EApp (EVar "Some") (EVar "RTChar")))
(DFunDef false "scalarHeadType" ((PLit (LString "String"))) (EApp (EVar "Some") (EVar "RTString")))
(DFunDef false "scalarHeadType" ((PLit (LString "Unit"))) (EApp (EVar "Some") (EVar "RTUnit")))
(DFunDef false "scalarHeadType" ((PLit (LString "U64"))) (EApp (EVar "Some") (EVar "RTU64")))
(DFunDef false "scalarHeadType" ((PLit (LString "I64"))) (EApp (EVar "Some") (EVar "RTI64")))
(DFunDef false "scalarHeadType" ((PLit (LString "U32"))) (EApp (EVar "Some") (EVar "RTU32")))
(DFunDef false "scalarHeadType" ((PLit (LString "I32"))) (EApp (EVar "Some") (EVar "RTI32")))
(DFunDef false "scalarHeadType" ((PLit (LString "U16"))) (EApp (EVar "Some") (EVar "RTU16")))
(DFunDef false "scalarHeadType" ((PLit (LString "U8"))) (EApp (EVar "Some") (EVar "RTU8")))
(DFunDef false "scalarHeadType" (PWild) (EVar "None"))
(DTypeSig false "bindSigEdits" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyApp (TyCon "Option") (TyCon "RuntimeType")))) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "RowEdit"))))))
(DFunDef false "bindSigEdits" ((PVar "sigs") (PCon "CBind" (PVar "name") (PVar "clauses") PWild (PVar "bid"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "sigs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "ptys") (PVar "ret"))) () (EIf (EApp (EApp (EVar "allList") (EApp (EVar "clauseTakes") (EApp (EVar "listLen") (EVar "ptys")))) (EVar "clauses")) (EBinOp "::" (ETuple (EApp (EVar "binderOrdinal") (EVar "bid")) (EApp (EApp (EVar "functionSigEdit") (EVar "ptys")) (EVar "ret"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "clauseParamEdits") (EVar "ptys"))) (EVar "clauses"))) (EListLit)))))
(DTypeSig false "clauseTakes" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "clauseTakes" ((PVar "n") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "==" (EApp (EVar "listLen") (EVar "pats")) (EVar "n")))
(DTypeSig false "functionSigEdit" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyFun (TyApp (TyCon "Option") (TyCon "RuntimeType")) (TyCon "RowEdit"))))
(DFunDef false "functionSigEdit" ((PList) (PVar "ret")) (EApp (EApp (EVar "RowEdit") (EVar "ret")) (EVar "ret")))
(DFunDef false "functionSigEdit" (PWild (PVar "ret")) (EApp (EApp (EVar "RowEdit") (EVar "None")) (EVar "ret")))
(DTypeSig false "clauseParamEdits" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "RowEdit"))))))
(DFunDef false "clauseParamEdits" ((PVar "ptys") (PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "paramSigEdits") (EVar "ptys")) (EVar "pats")))
(DTypeSig false "paramSigEdits" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "RowEdit"))))))
(DFunDef false "paramSigEdits" ((PCons (PCon "Some" (PVar "t")) (PVar "tys")) (PCons (PCon "PVar" PWild PWild (PVar "bid")) (PVar "pats"))) (EBinOp "::" (ETuple (EApp (EVar "binderOrdinal") (EVar "bid")) (EApp (EApp (EVar "RowEdit") (EApp (EVar "Some") (EVar "t"))) (EVar "None"))) (EApp (EApp (EVar "paramSigEdits") (EVar "tys")) (EVar "pats"))))
(DFunDef false "paramSigEdits" ((PCons PWild (PVar "tys")) (PCons PWild (PVar "pats"))) (EApp (EApp (EVar "paramSigEdits") (EVar "tys")) (EVar "pats")))
(DFunDef false "paramSigEdits" (PWild PWild) (EListLit))
(DTypeSig false "applyRowEdit" (TyFun (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "RowEdit")) (TyFun (TyCon "BinderRow") (TyCon "BinderRow"))))
(DFunDef false "applyRowEdit" ((PVar "edits") (PVar "row")) (EMatch (EApp (EApp (EVar "BM.get") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (EVar "edits")) (arm (PCon "Some" (PCon "RowEdit" (PVar "ty") (PVar "ret"))) () (ERecordCreate "BinderRow" ((fa "brId" (EFieldAccess (EVar "row") "brId")) (fa "brName" (EFieldAccess (EVar "row") "brName")) (fa "brType" (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "row") "brType")) (EVar "ty"))) (fa "brReturns" (EMatch (EVar "ret") (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Some") (EVar "t"))) (arm (PCon "None") () (EFieldAccess (EVar "row") "brReturns")))) (fa "brSigned" (EFieldAccess (EVar "row") "brSigned"))))) (arm (PCon "None") () (EVar "row"))))
(DTypeSig true "validateFfiExternTypeNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "validateFfiExternTypeNames" ((PVar "rows")) (EBlock (DoExpr (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EVar "omEmpty")) (EApp (EApp (EVar "hostRows") (ELit (LString "c"))) (EVar "rows")))) (DoExpr (EVar "rows"))))
(DTypeSig false "ffiCheckExternRowsDistinct" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (TyCon "Unit"))))
(DFunDef false "ffiCheckExternRowsDistinct" (PWild (PList)) (ELit LUnit))
(DFunDef false "ffiCheckExternRowsDistinct" ((PVar "seen") (PCons (PTuple (PVar "n") (PTuple (PVar "sym") (PVar "sh"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "ffiRowShapeKey") (EVar "sh"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "sym")) (EVar "seen")) (arm (PCon "None") () (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ETuple (EVar "n") (EVar "k"))) (EVar "seen"))) (EVar "rest"))) (arm (PCon "Some" (PTuple PWild (PVar "prev"))) ((GBool (EBinOp "==" (EVar "prev") (EVar "k")))) (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EVar "seen")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "prevName") (PVar "prev"))) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration collision: the C symbol `")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "` is declared twice with different signatures.\ncolliding symbol: "))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "\nMedaka names: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "externNamesApart") (EVar "sym")) (EVar "prevName")) (EVar "n")))) (ELit (LString "\ndeclaration 1: "))) (EApp (EVar "$core.display") (EVar "prev"))) (ELit (LString "\ndeclaration 2: "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "\nTwo foreign declarations bind ONE C symbol (by name or by a `bind c` clause), so they name ONE C function and only one of these two signatures can describe it. The other declaration's calls would be marshalled through the wrong signature -- a wrong value at exit 0, or a memory fault. Give the two declarations the same signature, or bind the differing one to a differently-named C symbol.")))))))))
(DTypeSig false "ffiRowShapeKey" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")) (TyCon "String")))
(DFunDef false "ffiRowShapeKey" ((PTuple (PVar "args") (PVar "ret"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "args")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString ""))))
(DTypeSig false "methodRetTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "methodRetTy" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodRetTy") (EVar "t")))
(DFunDef false "methodRetTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodRetTy") (EVar "t")))
(DFunDef false "methodRetTy" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "methodRetTy") (EVar "b")))
(DFunDef false "methodRetTy" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "methodRetTy") (EVar "t")))
(DFunDef false "methodRetTy" ((PVar "t")) (EVar "t"))
(DTypeSig false "selfFnPositions" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "selfFnPositions" (PWild (PList) PWild) (EListLit))
(DFunDef false "selfFnPositions" ((PVar "i") (PCons (PVar "t") (PVar "ts")) (PVar "params")) (EIf (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "selfFnPositions") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "ts")) (EVar "params"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "selfFnPositions") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "ts")) (EVar "params")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tyIsFunReturningSelf" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyFun" PWild (PVar "b")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EApp (EVar "methodResultTy") (EVar "b"))) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" (PWild PWild) (EVar "False"))
(DTypeSig false "funClausesOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "SymbolOrigins") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "OriginClause"))))))
(DFunDef false "funClausesOf" ((PVar "facts") (PVar "origins") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "originClauses") (EVar "facts")) (EVar "origins")) (EVar "n")) (EVar "site")) (EVar "bid")) (EApp (EApp (EVar "FunClause") (EVar "pats")) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "letGroupClausesOf") (EVar "facts")) (EVar "origins")) (EVar "binds")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "d") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "letGroupClausesOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "SymbolOrigins") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "OriginClause"))))))
(DFunDef false "letGroupClausesOf" ((PVar "facts") (PVar "origins") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EApp (EVar "originClauses") (EVar "facts")) (EVar "origins")) (EVar "n")) (EVar "site")) (EVar "bid"))) (EVar "clauses")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "originClauses" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderId") (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "OriginClause")))))))))
(DFunDef false "originClauses" ((PVar "facts") (PVar "origins") (PVar "n") (PVar "site") (PVar "bid") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EVar "functionOrigin") (EVar "origins")) (EVar "bid")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "OriginClause") (EVar "origin")) (EVar "n")) (EVar "c")) (EVar "site")) (EVar "bid")))) (EApp (EApp (EApp (EVar "lowerClauses") (EVar "facts")) (EVar "pats")) (EVar "body"))))))
(DTypeSig false "ctorArities" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "ctorArities" ((PList)) (EListLit))
(DFunDef false "ctorArities" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "variants"))) false) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "variantArity")) (EVar "variants")) (EApp (EVar "ctorArities") (EVar "rest"))))
(DFunDef false "ctorArities" ((PCons (PRec "DNewtype" ((rf "newtypeCtor" (PVar "con"))) false) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "con") (ELit (LInt 1))) (EApp (EVar "ctorArities") (EVar "rest"))))
(DFunDef false "ctorArities" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "ctorArities") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "ctorArities" ((PCons PWild (PVar "rest"))) (EApp (EVar "ctorArities") (EVar "rest")))
(DTypeSig false "nodeTag" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "nodeTag" ((PCon "ESection" PWild)) (ELit (LString "ESection")))
(DFunDef false "nodeTag" ((PCon "EGuards" PWild)) (ELit (LString "EGuards")))
(DFunDef false "nodeTag" ((PCon "EDo" PWild PWild)) (ELit (LString "EDo")))
(DFunDef false "nodeTag" ((PCon "EStringInterp" PWild)) (ELit (LString "EStringInterp")))
(DFunDef false "nodeTag" ((PCon "EVariantUpdate" PWild PWild PWild PWild)) (ELit (LString "EVariantUpdate")))
(DFunDef false "nodeTag" ((PCon "EMapLit" PWild PWild)) (ELit (LString "EMapLit")))
(DFunDef false "nodeTag" ((PCon "ESetLit" PWild PWild)) (ELit (LString "ESetLit")))
(DFunDef false "nodeTag" ((PCon "EAsPat" PWild PWild)) (ELit (LString "EAsPat")))
(DFunDef false "nodeTag" ((PCon "EOrPat" PWild)) (ELit (LString "EOrPat")))
(DFunDef false "nodeTag" ((PCon "EMethodRef" PWild)) (ELit (LString "EMethodRef")))
(DFunDef false "nodeTag" ((PCon "EDictApp" PWild)) (ELit (LString "EDictApp")))
(DFunDef false "nodeTag" (PWild) (ELit (LString "?")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigins" false) (mem "SymbolOrigin" true) (mem "CoreSymbolOrigins" true) (mem "originKey" false) (mem "functionOrigin" false) (mem "singleProgramOrigins" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "lowerExterns" false) (mem "saturateExternCalls" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("ir" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "InlineReach" true) (mem "inlineCallsFor" false))))
(DUse false (UseGroup ("ir" "core_opt_devirt") ((mem "directSoleImpl" false))))
(DUse false (UseGroup ("ir" "core_opt_lift") ((mem "liftLocalFunctions" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "siteGenericInt" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "simplifyProgram" false))))
(DUse false (UseGroup ("ir" "core_opt_static") ((mem "markStaticData" false))))
(DUse false (UseGroup ("ir" "core_opt_static_args") ((mem "specializeStaticArgs" false))))
(DUse false (UseGroup ("ir" "core_opt_wrapper") ((mem "rewrapForwards" false) (mem "splitWrappedFunctions" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "nestLetGroup" false))))
(DUse false (UseGroup ("ir" "occurrence_work") ((mem "OccurrenceWork" false) (mem "isAtomicArg" false) (mem "occurrenceWork" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "planConstructors" false) (mem "withConstructorPlan" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "inlineTrivialCalls" false) (mem "propagateLiteralGlobals" false) (mem "renameCapturingLocals" false))))
(DUse false (UseGroup ("ir" "core_specialize") ((mem "specializeDictionaries" false) (mem "specializeWithReport" false) (mem "defaultSpecializeBudget" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "CorePass" true) (mem "PassConfig" true) (mem "PassRun" true) (mem "PassFault" true) (mem "defaultPassConfig" false) (mem "runPasses" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "declaredRecordFieldOrders" false) (mem "methodLevelConstraints" false) (mem "isWildPat" false) (mem "variantArity" false) (mem "letBindName" false) (mem "noBinderId" false) (mem "BinderId" true) (mem "Lit" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "Pat" true) (mem "RecPatField" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "DoStmt" true) (mem "FieldAssign" true) (mem "LetBind" true) (mem "FunClause" true) (mem "Addr" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "hostRows" false) (mem "Attr" true) (mem "Variant" true) (mem "ConPayload" true) (mem "Field" true) (mem "Ty" true) (mem "Constraint" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "OpPlace" true) (mem "Route" true) (mem "TyConOrigin" true) (mem "ifaceIdentity" false) (mem "guardMissName" false) (mem "defaultReceiverDict" false) (mem "patHasOr" false) (mem "orCandidates" false) (mem "paramCandidates" false) (mem "armCandidates" false) (mem "armHasOr" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false) (mem "evDictRoutesIn" false) (mem "evMethodRoutesIn" false) (mem "evSiteHeadIn" false) (mem "evSiteScalarIn" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "isGivenRooted" false) (mem "ifaceMethodArityKey" false) (mem "ifaceWordOfKey" false) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false) (mem "ImplSym" true) (mem "noImplSym" false) (mem "CProgram" true) (mem "DeclFacts" true) (mem "EntryFact" true) (mem "MethodResultFact" true) (mem "noDeclFacts" false) (mem "CallMode" true) (mem "CallSite" true) (mem "mkApp" false) (mem "leadingDictParams" false) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true) (mem "siteSentinelName" false) (mem "mapProgramBinders" false) (mem "BinderSite" true) (mem "obviousRuntimeType" false) (mem "withBinderRows" false) (mem "LinkedRows" true) (mem "LinkedInstance" true) (mem "LinkedMethod" true) (mem "LinkedTables" true) (mem "noLinkedRows" false) (mem "withLinkedRows" false) (mem "entryValueArity" false) (mem "entryArityKey" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapProg" false) (mem "freshBinderId" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true) (mem "binderOrdinal" false) (mem "binderRowIn" false) (mem "BinderTypeTable" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("frontend" "marker") ((mem "localBoundNames" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false) (mem "InstanceShape" true) (mem "emptyDispositionTable" false) (mem "ifaceSuperCount" false) (mem "inheritorsOf" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false) (mem "buildIfaceDispatch" false) (mem "tyvarsInArgs" false) (mem "headTyconHead" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "exprStartLoc" false) (mem "isNoLoc" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "take" false) (mem "drop" false) (mem "range" false) (mem "sortBy" false) (mem "isSortedBy" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromPairs" false) (mem "omFromNames" false) (mem "omKeys" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "externNamesApart" false) (mem "injectiveIdent" false) (mem "displayCtorName" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "noneHeadTag" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false) (mem "reverseL" false) (mem "fallthroughName" false))))
(DTypeSig false "composeVar" (TyCon "String"))
(DFunDef false "composeVar" () (ELit (LString "$cf")))
(DTypeSig false "cmethodOf" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Route") (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route"))) (TyCon "CExpr"))))
(DFunDef false "cmethodOf" ((PVar "name") (PTuple (PVar "iface") (PVar "arity") (PVar "route") (PVar "implRoutes") (PVar "methodRoutes"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "route")) (EVar "implRoutes")) (EVar "methodRoutes"))))
(DTypeSig false "lower" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Expr") (TyCon "CExpr"))))
(DFunDef false "lower" (PWild (PCon "ELit" (PCon "LByte" (PVar "n")))) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "lower" (PWild (PCon "ELit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "lower" (PWild (PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EVar "CLit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "lower" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") PWild PWild)) (EApp (EVar "CLit") (EApp (EApp (EVar "LU64") (EVar "hi")) (EVar "lo"))))
(DFunDef false "lower" (PWild (PCon "EVar" (PVar "x"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))
(DFunDef false "lower" (PWild (PCon "ERef" (PVar "x") PWild)) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))
(DFunDef false "lower" (PWild (PCon "EVarAt" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "lower" ((PVar "facts") (PAs "app" (PCon "EApp" (PVar "f") (PVar "x")))) (EApp (EApp (EApp (EApp (EVar "lowerApp") (EVar "facts")) (EApp (EVar "exprStartLoc") (EVar "app"))) (EVar "f")) (EListLit (EVar "x"))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELam" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "lowered")) (EApp (EApp (EApp (EVar "orDefaultParams") (EVar "facts")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "params")) (EVar "lowered")))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELet" (PVar "site") (PCon "False") (PVar "pat") (PVar "e1") (PVar "e2"))) (EIf (EApp (EVar "patMayFail") (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EVar "letDecision") (EVar "facts")) (EVar "site")) (EVar "pat")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e1"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e2"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELet" PWild (PVar "recFlag") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recFlag")) (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e1"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e2"))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "nestLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerBind") (EVar "facts"))) (EVar "binds"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "lowerMatch") (EVar "facts")) (EVar "noDeclLoc")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "lower" ((PVar "facts") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "c"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "t"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "lowerBinop") (EVar "facts")) (EVar "op")) (EVar "l")) (EVar "r")) (ELit (LString ""))))
(DFunDef false "lower" ((PVar "facts") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EVar "op")) (EVar "AGlobal"))) (EListLit (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r")))))
(DFunDef false "lower" ((PVar "facts") (PCon "EUnOp" (PLit (LString "!")) (PVar "e") PWild)) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (ELit (LString "value"))) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))
(DFunDef false "lower" ((PVar "facts") (PCon "EUnOp" (PVar "op") (PVar "e") (PCon "OpPlace" PWild (PVar "ev")))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EApp (EApp (EVar "evSiteScalarIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))) (EVar "noDeclLoc")))
(DFunDef false "lower" ((PVar "facts") (PCon "ETuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "lower") (EVar "facts"))) (EVar "es"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EListLit" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EVar "lower") (EVar "facts"))) (EVar "es"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "lower") (EVar "facts"))) (EVar "es"))))
(DFunDef false "lower" ((PVar "facts") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "lo"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "lower" ((PVar "facts") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "lo"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "lower" (PWild (PCon "EIndex" PWild PWild)) (EApp (EVar "panic") (ELit (LString "EIndex is desugared to index before lowering"))))
(DFunDef false "lower" (PWild (PCon "ESlice" PWild PWild PWild PWild)) (EApp (EVar "panic") (ELit (LString "ESlice is desugared to slice before lowering"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EFieldAccess" (PVar "e") (PVar "f") (PVar "ev"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EVar "f")) (EApp (EApp (EVar "evSiteHeadIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))) (EUnOp "-" (ELit (LInt 1)))))
(DFunDef false "lower" ((PVar "facts") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerField") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "lower" ((PVar "facts") (PCon "ERecordUpdate" (PVar "base") (PVar "fields") (PVar "ev"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EApp (EApp (EVar "evSiteHeadIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerField") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EVariantUpdate" (PVar "con") (PVar "org") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EApp (EVar "variantUpdateDecision") (EApp (EVar "exprStartLoc") (EVar "base"))) (EVar "con")) (EVar "org")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerField") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "stmts"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EAnnot" (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild) (PRec "TyCon" ((rf "tyConName" (PVar "tag"))) false))) (EApp (EApp (EApp (EApp (EApp (EVar "lowerBinop") (EVar "facts")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")))
(DFunDef false "lower" ((PVar "facts") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e")))
(DFunDef false "lower" ((PVar "facts") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e")))
(DFunDef false "lower" ((PVar "facts") (PCon "EMethodAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EVar "cmethodOf") (EVar "name")) (EApp (EApp (EVar "evMethodRoutesIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))))
(DFunDef false "lower" ((PVar "facts") (PCon "EDictAt" (PVar "name") PWild (PVar "ev"))) (EMatch (EApp (EApp (EVar "evDictRoutesIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev")) (arm (PList) () (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))) (arm (PVar "routes") () (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))))
(DFunDef false "lower" ((PVar "facts") (PCon "ELoc" (PVar "l") (PCon "EMatch" (PVar "scrut") (PVar "arms")))) (EApp (EApp (EApp (EApp (EVar "lowerMatch") (EVar "facts")) (EVar "l")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "lower" ((PVar "facts") (PCon "ELoc" (PVar "loc") (PCon "EUnOp" (PLit (LString "-")) (PVar "e") (PCon "OpPlace" PWild (PVar "ev"))))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (ELit (LString "-"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EApp (EApp (EVar "evSiteScalarIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))) (EVar "loc")))
(DFunDef false "lower" ((PVar "facts") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e")))
(DFunDef false "lower" ((PVar "facts") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e")))
(DFunDef false "lower" (PWild (PVar "other")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "core_ir lower: unsupported node ")) (EApp (EVar "nodeTag") (EVar "other")))))
(DTypeSig false "lowerApp" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "CExpr"))))))
(DFunDef false "lowerApp" ((PVar "facts") (PVar "loc")) (ELetGroup ((lgb "go" (clause ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "args")) (EApp (EApp (EVar "go") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (clause ((PCon "ELoc" PWild (PCon "EApp" (PVar "f") (PVar "x"))) (PVar "args")) (EApp (EApp (EVar "go") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (clause ((PVar "head") (PVar "args")) (EBlock (DoLet false false (PVar "loweredHead") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "head"))) (DoLet false false (PVar "lowered") (EApp (EApp (EMethodRef "map") (EApp (EVar "lower") (EVar "facts"))) (EVar "args"))) (DoLet false false (PVar "site") (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "False")) (EIf (EBinOp "||" (EApp (EVar "isNoLoc") (EVar "loc")) (EApp (EVar "namesItsCaller") (EVar "loweredHead"))) (EVar "noDeclLoc") (EVar "loc")))) (DoExpr (EMatch (EVar "loweredHead") (arm (PCon "CApp" (PVar "f") (PVar "inner") PWild) () (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "inner") (EVar "lowered"))) (EVar "site"))) (arm (PVar "f") () (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "lowered")) (EVar "site"))))))))) (EVar "go")))
(DTypeSig false "namesItsCaller" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "namesItsCaller" ((PCon "CVar" (PLit (LString "stringSliceBytes")) PWild)) (EVar "True"))
(DFunDef false "namesItsCaller" (PWild) (EVar "False"))
(DTypeSig false "lowerBinop" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyCon "CExpr")))))))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString "&&")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r"))) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "False")))))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString "||")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l"))) (EApp (EVar "CLit") (EApp (EVar "LBool") (EVar "True")))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r"))))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString "|>")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EVar "lower") (EVar "facts")) (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l"))))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString ">>")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EApp (EApp (EVar "composition") (EVar "facts")) (EVar "l")) (EVar "r")) (EVar "composeLam")))
(DFunDef false "lowerBinop" ((PVar "facts") (PLit (LString "<<")) (PVar "l") (PVar "r") PWild) (EApp (EApp (EApp (EApp (EVar "composition") (EVar "facts")) (EVar "l")) (EVar "r")) (ELam ((PVar "g") (PVar "f")) (EApp (EApp (EVar "composeLam") (EVar "f")) (EVar "g")))))
(DFunDef false "lowerBinop" ((PVar "facts") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r"))) (EVar "tag")) (EApp (EVar "exprStartLoc") (EVar "l"))))
(DTypeSig false "composition" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyCon "CExpr"))))))
(DFunDef false "composition" ((PVar "facts") (PVar "l") (PVar "r") (PVar "compose")) (EApp (EApp (EApp (EVar "formedFirst") (ELit (LString "$cl"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "l"))) (ELam ((PVar "left")) (EApp (EApp (EApp (EVar "formedFirst") (ELit (LString "$cr"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "r"))) (EApp (EVar "compose") (EVar "left"))))))
(DTypeSig false "formedFirst" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "CExpr") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "formedFirst" (PWild (PAs "e" (POr (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild))) (PVar "body")) (EApp (EVar "body") (EVar "e")))
(DFunDef false "formedFirst" ((PVar "name") (PVar "e") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "e")) (EApp (EVar "body") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")))))
(DTypeSig false "composeLam" (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "composeLam" ((PVar "first") (PVar "second")) (EApp (EApp (EVar "CLam") (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "composeVar")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))) (EApp (EApp (EVar "mkApp") (EVar "second")) (EListLit (EApp (EApp (EVar "mkApp") (EVar "first")) (EListLit (EApp (EApp (EVar "CVar") (EVar "composeVar")) (EVar "AGlobal"))))))))
(DTypeSig false "lowerArm" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Arm") (TyCon "CArm"))))
(DFunDef false "lowerArm" ((PVar "facts") (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerGuard") (EVar "facts"))) (EVar "guards"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))))
(DTypeSig false "lowerGuard" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Guard") (TyCon "CGuard"))))
(DFunDef false "lowerGuard" ((PVar "facts") (PCon "GBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerGuard" ((PVar "facts") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EApp (EVar "eraseBytePat") (EVar "p"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DTypeSig false "lowerMatch" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CExpr"))))))
(DFunDef false "lowerMatch" ((PVar "facts") (PVar "site") (PVar "cscrut") (PVar "rawArms")) (EBlock (DoLet false false (PVar "arms") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "eraseMissPat") (EVar "eraseByteArm"))) (EVar "rawArms"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "lowerMatchErased") (EVar "facts")) (EVar "site")) (EVar "cscrut")) (EVar "arms")))))
(DTypeSig false "lowerMatchErased" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CExpr"))))))
(DFunDef false "lowerMatchErased" ((PVar "facts") (PVar "site") (PVar "cscrut") (PVar "arms")) (EIf (EApp (EApp (EDictApp "any") (EVar "armOr")) (EVar "arms")) (EBlock (DoLet false false (PVar "carms") (EApp (EApp (EApp (EVar "lowerOrArms") (EVar "facts")) (ELit (LInt 0))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "cscrut")) (EVar "carms")) (EApp (EApp (EVar "compileArmsC") (EApp (EVar "NoArm") (EVar "site"))) (EVar "carms"))))) (EIf (EApp (EApp (EVar "allList") (EVar "armTreeable")) (EVar "arms")) (EApp (EApp (EApp (EVar "CDecision") (EVar "cscrut")) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerArm") (EVar "facts"))) (EVar "arms"))) (EApp (EApp (EVar "compileArms") (EApp (EVar "NoArm") (EVar "site"))) (EVar "arms"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "CMatch") (EVar "cscrut")) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerArm") (EVar "facts"))) (EVar "arms"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "letDecision" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "letDecision" ((PVar "facts") (PVar "site") (PVar "rawPat") (PVar "scrut") (PVar "body")) (EBlock (DoLet false false (PVar "pat") (EApp (EVar "eraseBytePat") (EVar "rawPat"))) (DoLet false false (PVar "arms") (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EListLit)))) (EApp (EVar "orCandidates") (EVar "pat")))) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EApp (EVar "LetRefuted") (EVar "site"))) (EVar "arms"))))))
(DTypeSig false "variantUpdateDecision" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr")))))))
(DFunDef false "variantUpdateDecision" ((PVar "site") (PVar "con") (PVar "org") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "temp") (EApp (EApp (EVar "CVar") (EVar "variantBaseTemp")) (EVar "AGlobal"))) (DoLet false false (PVar "arms") (EListLit (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "con")) (EVar "org")) (EListLit)) (EVar "False"))) (EListLit)) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "temp")) (EVar "fields"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "variantBaseTemp")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "base")) (EApp (EApp (EApp (EVar "CDecision") (EVar "temp")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EApp (EApp (EVar "VariantMiss") (EVar "site")) (EApp (EVar "displayCtorName") (EVar "con")))) (EVar "arms")))))))
(DTypeSig false "variantBaseTemp" (TyCon "String"))
(DFunDef false "variantBaseTemp" () (ELit (LString "$vu$base")))
(DTypeSig false "armOr" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armOr" ((PCon "Arm" (PVar "pat") (PVar "guards") PWild)) (EApp (EApp (EVar "armHasOr") (EVar "pat")) (EVar "guards")))
(DTypeSig false "lowerOrArms" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyCon "CArm"))))))
(DFunDef false "lowerOrArms" (PWild PWild (PList)) (EListLit))
(DFunDef false "lowerOrArms" ((PVar "facts") (PVar "n") (PCons (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "cands") (EApp (EApp (EVar "armCandidates") (EVar "pat")) (EVar "guards"))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (EVar "n")) (EVar "cands")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))) (EApp (EApp (EApp (EVar "lowerOrArms") (EVar "facts")) (EBinOp "+" (EVar "n") (EApp (EVar "listLen") (EVar "cands")))) (EVar "rest"))))))
(DTypeSig false "candidateArms" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "Guard")))) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CArm")))))))
(DFunDef false "candidateArms" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "candidateArms" ((PVar "facts") (PVar "n") (PCons (PTuple (PVar "p") (PVar "gs")) (PVar "more")) (PVar "body")) (EBinOp "::" (EApp (EApp (EApp (EVar "CArm") (EVar "p")) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerGuard") (EVar "facts"))) (EVar "gs"))) (EVar "body")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "cand")) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EVar "fst") (EVar "cand"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerGuard") (EVar "facts"))) (EApp (EVar "snd") (EVar "cand")))) (EVar "n")))) (EVar "more"))))
(DTypeSig false "orParams" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr") (TyCon "Pat"))))
(DFunDef false "orParams" ((PVar "pats")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "orParamNames") (ELit (LInt 0))) (EVar "pats"))) (DoLet false false (PVar "params") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "named"))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "named")) (arm (PList (PTuple (PVar "v") (PVar "p"))) () (ETuple (EVar "params") (EApp (EApp (EVar "CVar") (EVar "v")) (EVar "AGlobal")) (EVar "p"))) (arm (PVar "tested") () (ETuple (EVar "params") (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "CVar") (EApp (EVar "fst") (EVar "t"))) (EVar "AGlobal")))) (EVar "tested"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "tested")))))))))
(DTypeSig false "orParamNames" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Pat"))))))))
(DFunDef false "orParamNames" (PWild (PList)) (EListLit))
(DFunDef false "orParamNames" ((PVar "i") (PCons (PVar "p") (PVar "rest"))) (EIf (EApp (EVar "patHasOr") (EVar "p")) (EBlock (DoLet false false (PVar "v") (EBinOp "++" (ELit (LString "$or")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "PVar") (EVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")) (EListLit (ETuple (EVar "v") (EVar "p")))) (EApp (EApp (EVar "orParamNames") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "p") (EListLit)) (EApp (EApp (EVar "orParamNames") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "orDecision" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "FailSite") (TyFun (TyCon "CExpr") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr"))))))))
(DFunDef false "orDecision" ((PVar "facts") (PVar "site") (PVar "scrut") (PVar "pat") (PVar "body") (PVar "tail")) (EBlock (DoLet false false (PVar "cands") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EListLit)))) (EApp (EVar "orCandidates") (EVar "pat")))) (DoLet false false (PVar "arms") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (ELit (LInt 0))) (EVar "cands")) (EVar "body")) (EVar "tail"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EVar "site")) (EVar "arms"))))))
(DTypeSig false "lowerOrClause" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))))
(DFunDef false "lowerOrClause" ((PVar "facts") (PVar "rawPats") (PVar "body")) (EApp (EApp (EApp (EVar "lowerErasedClause") (EVar "facts")) (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "rawPats"))) (EVar "body")))
(DTypeSig false "lowerErasedClause" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))))
(DFunDef false "lowerErasedClause" ((PVar "facts") (PVar "pats") (PVar "body")) (EIf (EApp (EApp (EDictApp "any") (EVar "patHasOr")) (EVar "pats")) (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))) (DoExpr (EIf (EApp (EVar "cFallsThrough") (EVar "lowered")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ps")) (ETuple (EVar "ps") (EVar "lowered")))) (EApp (EVar "paramCandidates") (EVar "pats"))) (EBlock (DoLet false false (PVar "miss") (EApp (EApp (EApp (EVar "CArm") (EVar "PWild")) (EListLit)) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EVar "fallthroughName")) (EVar "AGlobal"))) (EListLit (EApp (EVar "CLit") (EVar "LUnit")))))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "orTested") (EVar "facts")) (EVar "pats")) (EVar "lowered")) (EListLit (EVar "miss"))))))))) (EIf (EVar "otherwise") (EListLit (ETuple (EVar "pats") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cFallsThrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "cFallsThrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "cFallsThrough" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "f")) (EApp (EApp (EDictApp "any") (EVar "cFallsThrough")) (EVar "args"))))
(DFunDef false "cFallsThrough" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "c")) (EApp (EVar "cFallsThrough") (EVar "t"))) (EApp (EVar "cFallsThrough") (EVar "f"))))
(DFunDef false "cFallsThrough" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "e1")) (EApp (EVar "cFallsThrough") (EVar "e2"))))
(DFunDef false "cFallsThrough" ((PCon "CLetGroup" PWild (PVar "b"))) (EApp (EVar "cFallsThrough") (EVar "b")))
(DFunDef false "cFallsThrough" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EVar "stmtFallsThrough")) (EVar "stmts")))
(DFunDef false "cFallsThrough" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "scrut")) (EApp (EApp (EDictApp "any") (EVar "armFallsThrough")) (EVar "arms"))))
(DFunDef false "cFallsThrough" ((PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EVar "cFallsThrough") (EVar "scrut")) (EApp (EApp (EDictApp "any") (EVar "armFallsThrough")) (EVar "arms"))))
(DFunDef false "cFallsThrough" ((POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild) (PCon "CStatic" PWild))) (EVar "False"))
(DTypeSig false "stmtFallsThrough" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtFallsThrough" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DFunDef false "stmtFallsThrough" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DFunDef false "stmtFallsThrough" ((PCon "CSAssign" PWild (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DTypeSig false "armFallsThrough" (TyFun (TyCon "CArm") (TyCon "Bool")))
(DFunDef false "armFallsThrough" ((PCon "CArm" PWild (PVar "gs") (PVar "b"))) (EBinOp "||" (EApp (EApp (EDictApp "any") (EVar "guardFallsThrough")) (EVar "gs")) (EApp (EVar "cFallsThrough") (EVar "b"))))
(DFunDef false "armFallsThrough" ((PCon "CArmAlt" PWild (PVar "gs") PWild)) (EApp (EApp (EDictApp "any") (EVar "guardFallsThrough")) (EVar "gs")))
(DTypeSig false "guardFallsThrough" (TyFun (TyCon "CGuard") (TyCon "Bool")))
(DFunDef false "guardFallsThrough" ((PCon "CGBool" (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DFunDef false "guardFallsThrough" ((PCon "CGBind" PWild (PVar "e"))) (EApp (EVar "cFallsThrough") (EVar "e")))
(DTypeSig false "patMayFail" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patMayFail" ((PCon "PWild")) (EVar "False"))
(DFunDef false "patMayFail" ((PCon "PVar" PWild PWild PWild)) (EVar "False"))
(DFunDef false "patMayFail" ((PCon "PLit" (PCon "LUnit"))) (EVar "False"))
(DFunDef false "patMayFail" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patMayFail") (EVar "p")))
(DFunDef false "patMayFail" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patMayFail")) (EVar "ps")))
(DFunDef false "patMayFail" ((POr (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild))) (EVar "True"))
(DTypeSig false "lowerStmts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "lowerStmts" (PWild (PList)) (EListLit))
(DFunDef false "lowerStmts" ((PVar "facts") (PCons (PCon "DoLet" PWild (PCon "False") (PVar "pat") (PVar "e") (PVar "site")) (PVar "rest"))) (EIf (EApp (EVar "patMayFail") (EVar "pat")) (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EApp (EApp (EApp (EVar "letDecision") (EVar "facts")) (EVar "site")) (EVar "pat")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lowerStmts" ((PVar "facts") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "lowerStmt") (EVar "facts")) (EVar "s")) (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "rest"))))
(DTypeSig false "armTreeable" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armTreeable" ((PCon "Arm" (PVar "pat") PWild PWild)) (EApp (EVar "treeablePat") (EVar "pat")))
(DTypeSig false "treeablePat" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "treeablePat" ((PCon "PWild")) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PLit" PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "args")))
(DFunDef false "treeablePat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "&&" (EApp (EVar "treeablePat") (EVar "h")) (EApp (EVar "treeablePat") (EVar "t"))))
(DFunDef false "treeablePat" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "treeablePat") (EVar "p")))
(DFunDef false "treeablePat" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "treeablePat" ((PCon "POr" (PVar "ps"))) (EApp (EApp (EVar "allList") (EVar "treeablePat")) (EVar "ps")))
(DFunDef false "treeablePat" ((PCon "PAnn" PWild PWild)) (EVar "False"))
(DTypeSig false "compileArms" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CTree"))))
(DFunDef false "compileArms" ((PVar "site") (PVar "arms")) (EApp (EApp (EApp (EVar "compileTree") (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "armHasGuard")) (EVar "arms"))) (EApp (EApp (EVar "initialRows") (EVar "arms")) (ELit (LInt 0)))))
(DTypeSig false "armHasGuard" (TyFun (TyCon "Arm") (TyCon "Bool")))
(DFunDef false "armHasGuard" ((PCon "Arm" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DTypeSig true "patNeedsGuard" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patNeedsGuard" ((PCon "PRng" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((PCon "PCon" PWild PWild (PVar "args"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "args")))
(DFunDef false "patNeedsGuard" ((PCon "PCons" (PVar "h") (PVar "t"))) (EBinOp "||" (EApp (EVar "patNeedsGuard") (EVar "h")) (EApp (EVar "patNeedsGuard") (EVar "t"))))
(DFunDef false "patNeedsGuard" ((PCon "PList" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "ps")))
(DFunDef false "patNeedsGuard" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EVar "ps")))
(DFunDef false "patNeedsGuard" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "patNeedsGuard") (EVar "p")))
(DFunDef false "patNeedsGuard" ((PCon "POr" PWild)) (EVar "True"))
(DFunDef false "patNeedsGuard" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PAnn" PWild PWild))) (EVar "False"))
(DTypeSig false "initialRows" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "initialRows" ((PList) PWild) (EListLit))
(DFunDef false "initialRows" ((PCons (PCon "Arm" (PVar "pat") PWild PWild) (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (EListLit (EApp (EVar "canonPat") (EVar "pat"))) (EVar "i")) (EApp (EApp (EVar "initialRows") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig true "compileTree" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "compileTree" ((PVar "site") (PVar "guards") (PVar "rows")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EApp (EApp (EVar "compileTreeG") (EApp (EApp (EApp (EVar "guardSet") (ELit (LInt 0))) (EVar "guards")) (EVar "omEmpty"))) (EVar "rows"))))
(DTypeSig false "withFailSite" (TyFun (TyCon "FailSite") (TyFun (TyCon "CTree") (TyCon "CTree"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTFail" PWild)) (EApp (EVar "CTFail") (EVar "site")))
(DFunDef false "withFailSite" (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EVar "CTLeaf") (EVar "i")))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTGuard" (PVar "i") (PVar "t"))) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTSwitch" (PVar "bs") (PVar "d"))) (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EMethodRef "map") (EApp (EVar "failSiteBranch") (EVar "site"))) (EVar "bs"))) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "d"))))
(DFunDef false "withFailSite" ((PVar "site") (PCon "CTDrop" (PVar "t"))) (EApp (EVar "CTDrop") (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DTypeSig false "failSiteBranch" (TyFun (TyCon "FailSite") (TyFun (TyCon "CTBranch") (TyCon "CTBranch"))))
(DFunDef false "failSiteBranch" ((PVar "site") (PCon "CTBranch" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "CTBranch") (EVar "h")) (EApp (EApp (EVar "withFailSite") (EVar "site")) (EVar "t"))))
(DTypeSig false "treeFailSite" (TyFun (TyCon "CTree") (TyCon "FailSite")))
(DFunDef false "treeFailSite" ((PVar "t")) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EApp (EVar "NoArm") (EVar "noDeclLoc")))))
(DTypeSig false "treeFailSiteOpt" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "FailSite"))))
(DFunDef false "treeFailSiteOpt" ((PCon "CTFail" (PVar "s"))) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "treeFailSiteOpt" ((PCon "CTLeaf" PWild)) (EVar "None"))
(DFunDef false "treeFailSiteOpt" ((PCon "CTGuard" PWild (PVar "t"))) (EApp (EVar "treeFailSiteOpt") (EVar "t")))
(DFunDef false "treeFailSiteOpt" ((PCon "CTSwitch" (PVar "bs") (PVar "d"))) (EMatch (EApp (EVar "firstBranchFailSite") (EVar "bs")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EApp (EVar "treeFailSiteOpt") (EVar "d")))))
(DFunDef false "treeFailSiteOpt" ((PCon "CTDrop" (PVar "t"))) (EApp (EVar "treeFailSiteOpt") (EVar "t")))
(DTypeSig false "firstBranchFailSite" (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyCon "Option") (TyCon "FailSite"))))
(DFunDef false "firstBranchFailSite" ((PList)) (EVar "None"))
(DFunDef false "firstBranchFailSite" ((PCons (PCon "CTBranch" PWild (PVar "t")) (PVar "rest"))) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "None") () (EApp (EVar "firstBranchFailSite") (EVar "rest")))))
(DTypeSig false "guardSet" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "guardSet" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "guardSet" ((PVar "i") (PCons (PCon "True") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardSet") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EVar "i"))) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "guardSet" ((PVar "i") (PCons (PCon "False") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "guardSet") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc")))
(DTypeSig false "compileTreeG" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))
(DFunDef false "compileTreeG" (PWild (PList)) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc"))))
(DFunDef false "compileTreeG" ((PVar "guards") (PCons (PVar "row") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "compileRows") (EVar "guards")) (EVar "row")) (EVar "rest")) (EBinOp "::" (EVar "row") (EVar "rest"))))
(DTypeSig false "compileRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))))
(DFunDef false "compileRows" ((PVar "guards") (PTuple (PVar "pats") (PVar "i")) (PVar "rest") (PVar "rows")) (EIf (EApp (EVar "allWild") (EVar "pats")) (EApp (EApp (EApp (EVar "leafOrGuard") (EVar "guards")) (EVar "i")) (EVar "rest")) (EIf (EApp (EApp (EVar "anyList") (EVar "rowHasCon")) (EVar "rows")) (EApp (EApp (EVar "buildConSwitch") (EVar "guards")) (EVar "rows")) (EIf (EApp (EApp (EVar "anyList") (EVar "rowHasLit")) (EVar "rows")) (EApp (EApp (EVar "buildLitSwitch") (EVar "guards")) (EVar "rows")) (EIf (EVar "otherwise") (EApp (EVar "CTDrop") (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EApp (EMethodRef "map") (EVar "dropHead")) (EVar "rows")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "leafOrGuard" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree")))))
(DFunDef false "leafOrGuard" ((PVar "guards") (PVar "i") (PVar "rest")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "guards")) (EApp (EApp (EVar "CTGuard") (EVar "i")) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "CTLeaf") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildConSwitch" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))
(DFunDef false "buildConSwitch" ((PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EVar "conBuckets") (ELit (LInt 0))) (EVar "rows")) (EVar "omEmpty"))) (DoLet false false (PVar "wilds") (EApp (EApp (EVar "wildTailRows") (ELit (LInt 0))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "conBranch") (EVar "guards")) (EVar "buckets")) (EVar "wilds"))) (EApp (EVar "distinctConHeads") (EVar "rows")))) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EVar "defaultMatrix") (EVar "rows")))))))
(DTypeSig false "conBranch" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "CTBranch"))))))
(DFunDef false "conBranch" ((PVar "guards") (PVar "buckets") (PVar "wilds") (PTuple (PVar "c") (PVar "a"))) (EApp (EApp (EVar "CTBranch") (EApp (EApp (EVar "decodeHead") (EVar "c")) (EVar "a"))) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EApp (EVar "mergeByOrd") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketRows") (EVar "c")) (EVar "buckets")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "padWildRow") (EVar "a"))) (EVar "wilds"))))))
(DTypeSig false "buildLitSwitch" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyCon "CTree"))))
(DFunDef false "buildLitSwitch" ((PVar "guards") (PVar "rows")) (EBlock (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EVar "litBuckets") (ELit (LInt 0))) (EVar "rows")) (EVar "omEmpty"))) (DoLet false false (PVar "wilds") (EApp (EApp (EVar "wildTailRows") (ELit (LInt 0))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "CTSwitch") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "litBranch") (EVar "guards")) (EVar "buckets")) (EVar "wilds"))) (EApp (EVar "distinctLits") (EVar "rows")))) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EVar "defaultMatrix") (EVar "rows")))))))
(DTypeSig false "litBranch" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyCon "Lit") (TyCon "CTBranch"))))))
(DFunDef false "litBranch" ((PVar "guards") (PVar "buckets") (PVar "wilds") (PVar "l")) (EApp (EApp (EVar "CTBranch") (EApp (EVar "HLit") (EVar "l"))) (EApp (EApp (EVar "compileTreeG") (EVar "guards")) (EApp (EApp (EVar "mergeByOrd") (EApp (EVar "reverseL") (EApp (EApp (EVar "bucketRows") (EApp (EVar "litKey") (EVar "l"))) (EVar "buckets")))) (EVar "wilds")))))
(DTypeSig false "decodeHead" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "CHead"))))
(DFunDef false "decodeHead" ((PLit (LString "__cons__")) PWild) (EVar "HCons"))
(DFunDef false "decodeHead" ((PLit (LString "__nil__")) PWild) (EVar "HNil"))
(DFunDef false "decodeHead" ((PLit (LString "__unit__")) PWild) (EVar "HUnit"))
(DFunDef false "decodeHead" ((PLit (LString "__tuple__")) (PVar "a")) (EApp (EVar "HTuple") (EVar "a")))
(DFunDef false "decodeHead" ((PVar "c") (PVar "a")) (EApp (EApp (EVar "HCon") (EVar "c")) (EVar "a")))
(DTypeSig false "tupleName" (TyCon "String"))
(DFunDef false "tupleName" () (ELit (LString "__tuple__")))
(DTypeSig false "consName" (TyCon "String"))
(DFunDef false "consName" () (ELit (LString "__cons__")))
(DTypeSig false "nilName" (TyCon "String"))
(DFunDef false "nilName" () (ELit (LString "__nil__")))
(DTypeSig false "unitName" (TyCon "String"))
(DFunDef false "unitName" () (ELit (LString "__unit__")))
(DTypeSig false "eraseBytePat" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "eraseBytePat" ((PCon "PLit" (PCon "LByte" (PVar "n")))) (EApp (EVar "PLit") (EApp (EVar "LInt") (EVar "n"))))
(DFunDef false "eraseBytePat" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EVar "eraseBytePat") (EVar "h"))) (EApp (EVar "eraseBytePat") (EVar "t"))))
(DFunDef false "eraseBytePat" ((PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EVar "eraseBytePat") (EVar "p"))))
(DFunDef false "eraseBytePat" ((PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "ps"))))
(DFunDef false "eraseBytePat" ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EApp (EVar "eraseByteLit") (EVar "lo"))) (EApp (EVar "eraseByteLit") (EVar "hi"))) (EVar "incl")))
(DFunDef false "eraseBytePat" ((PCon "PRec" (PVar "n") (PVar "org") (PVar "fs") (PVar "open"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "n")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "eraseBytePatField")) (EVar "fs"))) (EVar "open")))
(DFunDef false "eraseBytePat" ((PAs "p" (POr (PCon "PLit" PWild) (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PAnn" PWild PWild)))) (EVar "p"))
(DTypeSig false "eraseBytePatField" (TyFun (TyCon "RecPatField") (TyCon "RecPatField")))
(DFunDef false "eraseBytePatField" ((PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PVar "sub"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EMethodRef "sub"))))
(DTypeSig false "eraseByteLit" (TyFun (TyCon "Lit") (TyCon "Lit")))
(DFunDef false "eraseByteLit" ((PCon "LByte" (PVar "n"))) (EApp (EVar "LInt") (EVar "n")))
(DFunDef false "eraseByteLit" ((PVar "l")) (EVar "l"))
(DTypeSig false "eraseMissPat" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseMissPat" ((PAs "arm" (PCon "Arm" (PCon "PVar" (PVar "name") PWild PWild) (PVar "guards") (PVar "body")))) (EIf (EBinOp "==" (EVar "name") (EVar "guardMissName")) (EApp (EApp (EApp (EVar "Arm") (EVar "PWild")) (EVar "guards")) (EVar "body")) (EVar "arm")))
(DFunDef false "eraseMissPat" ((PVar "arm")) (EVar "arm"))
(DTypeSig false "eraseByteArm" (TyFun (TyCon "Arm") (TyCon "Arm")))
(DFunDef false "eraseByteArm" ((PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "Arm") (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EVar "eraseByteGuard")) (EVar "guards"))) (EVar "body")))
(DTypeSig false "eraseByteGuard" (TyFun (TyCon "Guard") (TyCon "Guard")))
(DFunDef false "eraseByteGuard" ((PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "GBind") (EApp (EVar "eraseBytePat") (EVar "p"))) (EVar "e")))
(DFunDef false "eraseByteGuard" ((PVar "g")) (EVar "g"))
(DTypeSig true "canonPat" (TyFun (TyCon "Pat") (TyCon "Pat")))
(DFunDef false "canonPat" ((PCon "PVar" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PWild")) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LBool" (PCon "True")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "True"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LBool" (PCon "False")))) (EApp (EApp (EApp (EVar "PCon") (ELit (LString "False"))) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PCon "LUnit"))) (EApp (EApp (EApp (EVar "PCon") (EVar "unitName")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "canonPat" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "tupleName")) (EVar "OriginBuiltin")) (EApp (EApp (EMethodRef "map") (EVar "canonPat")) (EVar "ps"))))
(DFunDef false "canonPat" ((PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EVar "canonPat")) (EVar "args"))))
(DFunDef false "canonPat" ((PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EApp (EVar "PCon") (EVar "consName")) (EVar "OriginBuiltin")) (EListLit (EApp (EVar "canonPat") (EVar "h")) (EApp (EVar "canonPat") (EVar "t")))))
(DFunDef false "canonPat" ((PCon "PList" (PList))) (EApp (EApp (EApp (EVar "PCon") (EVar "nilName")) (EVar "OriginBuiltin")) (EListLit)))
(DFunDef false "canonPat" ((PCon "PList" (PCons (PVar "h") (PVar "r")))) (EApp (EApp (EApp (EVar "PCon") (EVar "consName")) (EVar "OriginBuiltin")) (EListLit (EApp (EVar "canonPat") (EVar "h")) (EApp (EVar "canonPat") (EApp (EVar "PList") (EVar "r"))))))
(DFunDef false "canonPat" ((PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EVar "canonPat") (EVar "p")))
(DFunDef false "canonPat" ((PCon "PRng" PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PRec" PWild PWild PWild PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "POr" PWild)) (EVar "PWild"))
(DFunDef false "canonPat" ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "canonPat") (EVar "p")))
(DTypeSig false "allWild" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "allWild" ((PVar "ps")) (EApp (EApp (EVar "allList") (EVar "isWildPat")) (EVar "ps")))
(DTypeSig false "rowHasCon" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "rowHasCon" ((PTuple (PCons (PCon "PCon" PWild PWild PWild) PWild) PWild)) (EVar "True"))
(DFunDef false "rowHasCon" (PWild) (EVar "False"))
(DTypeSig false "rowHasLit" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "rowHasLit" ((PTuple (PCons (PCon "PLit" PWild) PWild) PWild)) (EVar "True"))
(DFunDef false "rowHasLit" (PWild) (EVar "False"))
(DTypeSig false "dropHead" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))
(DFunDef false "dropHead" ((PTuple (PCons PWild (PVar "ps")) (PVar "i"))) (ETuple (EVar "ps") (EVar "i")))
(DFunDef false "dropHead" ((PTuple (PList) (PVar "i"))) (ETuple (EListLit) (EVar "i")))
(DTypeSig false "distinctConHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "distinctConHeads" ((PVar "rows")) (EApp (EApp (EVar "dedupHeads") (EApp (EVar "colHeads") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "colHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "colHeads" ((PList)) (EListLit))
(DFunDef false "colHeads" ((PCons (PTuple (PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) PWild) PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "c") (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "colHeads") (EVar "rest"))))
(DFunDef false "colHeads" ((PCons PWild (PVar "rest"))) (EApp (EVar "colHeads") (EVar "rest")))
(DTypeSig false "dedupHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "dedupHeads" ((PList) PWild) (EListLit))
(DFunDef false "dedupHeads" ((PCons (PTuple (PVar "c") (PVar "a")) (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen")) (EApp (EApp (EVar "dedupHeads") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "c") (EVar "a")) (EApp (EApp (EVar "dedupHeads") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "distinctLits" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Lit"))))
(DFunDef false "distinctLits" ((PVar "rows")) (EApp (EApp (EVar "dedupLits") (EApp (EVar "colLits") (EVar "rows"))) (EVar "omEmpty")))
(DTypeSig false "colLits" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Lit"))))
(DFunDef false "colLits" ((PList)) (EListLit))
(DFunDef false "colLits" ((PCons (PTuple (PCons (PCon "PLit" (PVar "l")) PWild) PWild) (PVar "rest"))) (EBinOp "::" (EVar "l") (EApp (EVar "colLits") (EVar "rest"))))
(DFunDef false "colLits" ((PCons PWild (PVar "rest"))) (EApp (EVar "colLits") (EVar "rest")))
(DTypeSig false "dedupLits" (TyFun (TyApp (TyCon "List") (TyCon "Lit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "Lit")))))
(DFunDef false "dedupLits" ((PList) PWild) (EListLit))
(DFunDef false "dedupLits" ((PCons (PVar "l") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "litKey") (EVar "l"))) (DoExpr (EMatch (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (arm (PCon "True") () (EApp (EApp (EVar "dedupLits") (EVar "rest")) (EVar "seen"))) (arm (PCon "False") () (EBinOp "::" (EVar "l") (EApp (EApp (EVar "dedupLits") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen")))))))))
(DTypeSig false "litKey" (TyFun (TyCon "Lit") (TyCon "String")))
(DFunDef false "litKey" ((PCon "LInt" (PVar "n"))) (EBinOp "++" (ELit (LString "i")) (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "litKey" ((PCon "LChar" (PVar "c"))) (EBinOp "++" (ELit (LString "c")) (EVar "c")))
(DFunDef false "litKey" ((PCon "LByte" (PVar "n"))) (EBinOp "++" (ELit (LString "y")) (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "litKey" ((PCon "LString" (PVar "s"))) (EBinOp "++" (ELit (LString "s")) (EVar "s")))
(DFunDef false "litKey" ((PCon "LFloat" (PVar "f"))) (EBinOp "++" (ELit (LString "f")) (EApp (EVar "floatToString") (EApp (EVar "normLitZero") (EVar "f")))))
(DFunDef false "litKey" ((PCon "LBool" (PCon "True"))) (ELit (LString "bT")))
(DFunDef false "litKey" ((PCon "LBool" (PCon "False"))) (ELit (LString "bF")))
(DFunDef false "litKey" ((PCon "LUnit")) (ELit (LString "u")))
(DFunDef false "litKey" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "w")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DFunDef false "litKey" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "i")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "hi")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "lo")))) (ELit (LString ""))))
(DTypeSig false "normLitZero" (TyFun (TyCon "Float") (TyCon "Float")))
(DFunDef false "normLitZero" ((PVar "f")) (EIf (EBinOp "==" (EVar "f") (ELit (LFloat 0.0))) (ELit (LFloat 0.0)) (EVar "f")))
(DTypeSig false "filterMapRows" (TyFun (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "filterMapRows" (PWild (PList)) (EListLit))
(DFunDef false "filterMapRows" ((PVar "f") (PCons (PVar "r") (PVar "rest"))) (EMatch (EApp (EVar "f") (EVar "r")) (arm (PCon "Some" (PVar "r2")) () (EBinOp "::" (EVar "r2") (EApp (EApp (EVar "filterMapRows") (EVar "f")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "filterMapRows") (EVar "f")) (EVar "rest")))))
(DTypeSig false "bucketRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))
(DFunDef false "bucketRows" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))
(DTypeSig false "pushBucket" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "pushBucket" ((PVar "k") (PVar "r") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "bucketRows") (EVar "k")) (EVar "m")))) (EVar "m")))
(DTypeSig false "conBuckets" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "conBuckets" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "conBuckets" ((PVar "k") (PCons (PTuple (PCons (PCon "PCon" (PVar "c") PWild (PVar "args")) (PVar "rest")) (PVar "i")) (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "conBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EApp (EApp (EApp (EVar "pushBucket") (EVar "c")) (ETuple (EVar "k") (ETuple (EBinOp "++" (EVar "args") (EVar "rest")) (EVar "i")))) (EVar "acc"))))
(DFunDef false "conBuckets" ((PVar "k") (PCons PWild (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "conBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EVar "acc")))
(DTypeSig false "litBuckets" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))))
(DFunDef false "litBuckets" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "litBuckets" ((PVar "k") (PCons (PTuple (PCons (PCon "PLit" (PVar "l")) (PVar "rest")) (PVar "i")) (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "litBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EApp (EApp (EApp (EVar "pushBucket") (EApp (EVar "litKey") (EVar "l"))) (ETuple (EVar "k") (ETuple (EVar "rest") (EVar "i")))) (EVar "acc"))))
(DFunDef false "litBuckets" ((PVar "k") (PCons PWild (PVar "more")) (PVar "acc")) (EApp (EApp (EApp (EVar "litBuckets") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")) (EVar "acc")))
(DTypeSig false "wildTailRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))))
(DFunDef false "wildTailRows" (PWild (PList)) (EListLit))
(DFunDef false "wildTailRows" ((PVar "k") (PCons (PTuple (PCons (PCon "PWild") (PVar "rest")) (PVar "i")) (PVar "more"))) (EBinOp "::" (ETuple (EVar "k") (ETuple (EVar "rest") (EVar "i"))) (EApp (EApp (EVar "wildTailRows") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more"))))
(DFunDef false "wildTailRows" ((PVar "k") (PCons PWild (PVar "more"))) (EApp (EApp (EVar "wildTailRows") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "more")))
(DTypeSig false "padWildRow" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "padWildRow" ((PVar "arity") (PTuple (PVar "k") (PTuple (PVar "ps") (PVar "i")))) (ETuple (EVar "k") (ETuple (EBinOp "++" (EApp (EApp (EVar "replicate") (EVar "arity")) (EVar "PWild")) (EVar "ps")) (EVar "i"))))
(DTypeSig false "mergeByOrd" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "mergeByOrd" ((PList) (PVar "ys")) (EApp (EApp (EMethodRef "map") (EVar "untagRow")) (EVar "ys")))
(DFunDef false "mergeByOrd" ((PVar "xs") (PList)) (EApp (EApp (EMethodRef "map") (EVar "untagRow")) (EVar "xs")))
(DFunDef false "mergeByOrd" ((PCons (PTuple (PVar "ka") (PVar "ra")) (PVar "xs")) (PCons (PTuple (PVar "kb") (PVar "rb")) (PVar "ys"))) (EIf (EBinOp "<" (EVar "ka") (EVar "kb")) (EBinOp "::" (EVar "ra") (EApp (EApp (EVar "mergeByOrd") (EVar "xs")) (EBinOp "::" (ETuple (EVar "kb") (EVar "rb")) (EVar "ys")))) (EBinOp "::" (EVar "rb") (EApp (EApp (EVar "mergeByOrd") (EBinOp "::" (ETuple (EVar "ka") (EVar "ra")) (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "untagRow" (TyFun (TyTuple (TyCon "Int") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))
(DFunDef false "untagRow" ((PTuple PWild (PVar "r"))) (EVar "r"))
(DTypeSig false "defaultMatrix" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))
(DFunDef false "defaultMatrix" ((PVar "rows")) (EApp (EApp (EVar "filterMapRows") (EVar "defRow")) (EVar "rows")))
(DTypeSig false "defRow" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))))
(DFunDef false "defRow" ((PTuple (PCons (PCon "PWild") (PVar "rest")) (PVar "i"))) (EApp (EVar "Some") (ETuple (EVar "rest") (EVar "i"))))
(DFunDef false "defRow" (PWild) (EVar "None"))
(DTypeSig false "lowerField" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "FieldAssign") (TyCon "CField"))))
(DFunDef false "lowerField" ((PVar "facts") (PCon "FieldAssign" (PVar "k") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DTypeSig false "lowerBind" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "LetBind") (TyCon "CBind"))))
(DFunDef false "lowerBind" ((PVar "facts") (PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "lowerClause") (EVar "facts"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "lowerClause" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "CClause")))))
(DFunDef false "lowerClause" ((PVar "facts") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "lowerClauses") (EVar "facts")) (EVar "pats")) (EVar "body")))
(DTypeSig false "lowerClauses" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "CClause"))))))
(DFunDef false "lowerClauses" ((PVar "facts") (PVar "pats") (PVar "body")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "CClause") (EApp (EVar "fst") (EVar "c"))) (EApp (EVar "snd") (EVar "c"))))) (EApp (EApp (EApp (EVar "lowerOrClause") (EVar "facts")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "lowerStmt" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "DoStmt") (TyCon "CStmt"))))
(DFunDef false "lowerStmt" ((PVar "facts") (PCon "DoExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerStmt" ((PVar "facts") (PCon "DoLet" PWild (PVar "recFlag") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "CSLet") (EVar "recFlag")) (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerStmt" ((PVar "facts") (PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerStmt" (PWild PWild) (EApp (EVar "panic") (ELit (LString "core_ir lower: unsupported block statement"))))
(DTypeSig true "lowerProgramWithFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))
(DFunDef false "lowerProgramWithFacts" ((PVar "facts") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EVar "lowerProgramWithFactsConfigured") (EVar "defaultPassConfig")) (EVar "facts")) (EVar "prog"))))
(DTypeSig true "lowerProgramWithFactsConfigured" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun")))))
(DFunDef false "lowerProgramWithFactsConfigured" ((PVar "config") (PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "prog")) (fa "pcLowering" (EVar "UntypedLowering")) (fa "pcFieldOrders" (EListLit)) (fa "pcNoInline" (EListLit)) (fa "pcWholeProgram" (EVar "False")) (fa "pcInterpreted" (EVar "False")) (fa "pcJitted" (EVar "False")) (fa "pcClosedRoots" (EVar "None")) (fa "pcLinked" (EVar "noLinkedRows")) (fa "pcEntries" (EListLit))))) (EVar "interpPasses")) (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EVar "None")) (EListLit)) (EVar "noLinkedRows")) (EVar "prog"))))
(DTypeSig true "lowerTypedProgramWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))
(DFunDef false "lowerTypedProgramWith" ((PVar "facts") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EVar "lowerTypedProgramConfigured") (EVar "defaultPassConfig")) (EVar "facts")) (EVar "prog"))))
(DTypeSig true "lowerTypedProgramConfigured" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun")))))
(DFunDef false "lowerTypedProgramConfigured" ((PVar "config") (PVar "facts") (PVar "prog")) (EBlock (DoLet false false (PVar "dispositions") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "disposition table: no elaboration has published one"))) (EFieldAccess (EVar "facts") "pfDispositions"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "prog")) (fa "pcLowering" (EVar "TypedLowering")) (fa "pcFieldOrders" (EListLit)) (fa "pcNoInline" (EListLit)) (fa "pcWholeProgram" (EVar "False")) (fa "pcInterpreted" (EVar "False")) (fa "pcJitted" (EVar "False")) (fa "pcClosedRoots" (EVar "None")) (fa "pcLinked" (EVar "noLinkedRows")) (fa "pcEntries" (EListLit))))) (EVar "interpPasses")) (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EApp (EVar "Some") (EVar "dispositions"))) (EListLit)) (EVar "noLinkedRows")) (EVar "prog"))))))
(DTypeSig false "lowerProgramWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram")))))))
(DFunDef false "lowerProgramWith" ((PVar "facts") (PVar "dispositions") (PVar "pins") (PVar "linked") (PVar "prog")) (EBlock (DoLet false false (PVar "origins") (EApp (EApp (EVar "originsFor") (EVar "facts")) (EVar "prog"))) (DoLet false false (PVar "groups") (EApp (EApp (EVar "lowerGroupsRaw") (EVar "facts")) (EVar "prog"))) (DoLet false false (PVar "ctorTypes") (EApp (EVar "buildCtorToType") (EVar "prog"))) (DoLet false false (PVar "impls") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplsRaw") (EVar "facts")) (EApp (EVar "buildIfaceDispatch") (EVar "prog"))) (EApp (EVar "instanceReqCounts") (EVar "prog"))) (EApp (EVar "declaredMethodArities") (EVar "prog"))) (EVar "dispositions")) (EApp (EApp (EVar "heirsOf") (EVar "linked")) (EVar "prog"))) (EVar "prog"))) (DoLet false false (PVar "symbols") (EApp (EApp (EApp (EApp (EVar "projectOrigins") (EVar "origins")) (EVar "groups")) (EVar "ctorTypes")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EVar "stampImplSymbolsWith") (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit"))) (EVar "pins")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EApp (EVar "ctorArities") (EVar "prog"))) (EVar "ctorTypes")) (EVar "impls")) (EApp (EVar "methodContextSlotCounts") (EVar "prog"))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (EVar "symbols"))))))))))
(DTypeSig false "noLetCheck" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "noLetCheck" (PWild) (EVar "False"))
(DTypeSig false "patCanMiss" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "patCanMiss" (PWild (PCon "PWild")) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PVar" PWild PWild PWild)) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PLit" (PCon "LUnit"))) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PLit" PWild)) (EVar "True"))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "patCanMiss") (EVar "sib")) (EVar "p")))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patCanMiss") (EVar "sib"))) (EVar "ps")))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBinOp "||" (EApp (EApp (EVar "ctorHasSibling") (EVar "sib")) (EVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "patCanMiss") (EVar "sib"))) (EVar "ps"))))
(DFunDef false "patCanMiss" (PWild (PCon "PRec" PWild PWild PWild PWild)) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (POr (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild))) (EVar "True"))
(DTypeSig false "ctorHasSibling" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorHasSibling" ((PVar "sib") (PVar "c")) (EApp (EApp (EVar "optionOr") (EVar "True")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "sib"))))
(DTypeSig false "siblingTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Bool"))))
(DFunDef false "siblingTable" ((PVar "t")) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EVar "typeCtorCounts") (EVar "t")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "siblingRows") (EVar "counts")) (EVar "t")) (EVar "omEmpty")))))
(DTypeSig false "typeCtorCounts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "typeCtorCounts" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "typeCtorCounts" ((PCons (PTuple PWild (PVar "ty")) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "n") (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EVar "acc")) (arm (PCon "Some" (PVar "k")) () (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (arm (PCon "None") () (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "typeCtorCounts") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "ty")) (EVar "n")) (EVar "acc"))))))
(DTypeSig false "siblingRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Bool")) (TyApp (TyCon "OrdMap") (TyCon "Bool"))))))
(DFunDef false "siblingRows" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "siblingRows" ((PVar "counts") (PCons (PTuple (PVar "c") (PVar "ty")) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "acc")) (EApp (EApp (EApp (EVar "siblingRows") (EVar "counts")) (EVar "rest")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "many") (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EVar "counts")) (arm (PCon "Some" (PVar "k")) () (EBinOp ">" (EVar "k") (ELit (LInt 1)))) (arm (PCon "None") () (EVar "True")))) (DoExpr (EApp (EApp (EApp (EVar "siblingRows") (EVar "counts")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "many")) (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "letDecisionSite" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "letDecisionSite" ((PVar "t")) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PCon "LetRefuted" (PVar "l"))) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None"))))
(DTypeSig false "refoldProgram" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "refoldProgram" ((PVar "keep") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") (PVar "mctx") (PVar "facts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldBind") (EVar "keep"))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldImpl") (EVar "keep"))) (EVar "implEntries"))) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "refoldBind" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "refoldBind" ((PVar "keep") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldClause") (EVar "keep"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "refoldClause" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "refoldClause" ((PVar "keep") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))))
(DTypeSig false "refoldImpl" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "refoldImpl" ((PVar "keep") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "ps")) (EVar "pats")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body")))))
(DFunDef false "refoldImpl" ((PVar "keep") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "ifaceId") (PVar "tag") (PVar "key") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceId")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "ps")) (EVar "pats")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body")))))
(DTypeSig false "refoldExpr" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CDecision" (PVar "scrut") (PList (PCon "CArm" (PVar "pat") (PList) (PVar "body"))) (PVar "tree"))) (EIf (EBinOp "&&" (EApp (EVar "isSomeLoc") (EApp (EVar "letDecisionSite") (EVar "tree"))) (EApp (EVar "not") (EApp (EVar "keep") (EVar "pat")))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldArm") (EVar "keep"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "refoldExpr" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "refoldExpr" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CApp" (PVar "f") (PVar "xs") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "f"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "xs"))) (EVar "site")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e1"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e2"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldBind") (EVar "keep"))) (EVar "binds"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldArm") (EVar "keep"))) (EVar "arms"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "c"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "t"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "l"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "es"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "es"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldField") (EVar "keep"))) (EVar "fields"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CFieldAccess" (PVar "ex") (PVar "f") (PVar "n") (PVar "o"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "ex"))) (EVar "f")) (EVar "n")) (EVar "o")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldField") (EVar "keep"))) (EVar "fields"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldField") (EVar "keep"))) (EVar "fields"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "es"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "lo"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "lo"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "stmts"))))
(DFunDef false "refoldExpr" (PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "r") (PVar "ir") (PVar "mr")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "r")) (EVar "ir")) (EVar "mr"))))
(DFunDef false "refoldExpr" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DTypeSig false "refoldStmts" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "refoldStmts" (PWild (PList)) (EListLit))
(DFunDef false "refoldStmts" ((PVar "keep") (PList (PCon "CSExpr" (PCon "CDecision" (PVar "scrut") (PList (PCon "CArm" (PVar "pat") (PList) (PCon "CBlock" (PVar "rest")))) (PVar "tree"))))) (EIf (EApp (EVar "isSomeLoc") (EApp (EVar "letDecisionSite") (EVar "tree"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (DoExpr (EIf (EApp (EVar "keep") (EVar "pat")) (EBlock (DoLet false false (PVar "body") (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EApp (EVar "CLit") (EVar "LUnit")) (EApp (EVar "CBlock") (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest"))))) (DoExpr (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut2")) (EListLit (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EListLit)) (EVar "body")))) (EVar "tree")))))) (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "scrut2")) (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refoldStmts" ((PVar "keep") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "refoldStmt") (EVar "keep")) (EVar "s")) (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest"))))
(DTypeSig false "refoldStmt" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "refoldStmt" ((PVar "keep") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DFunDef false "refoldStmt" ((PVar "keep") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EVar "pat")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DFunDef false "refoldStmt" ((PVar "keep") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DTypeSig false "refoldArm" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "refoldArm" ((PVar "keep") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldGuard") (EVar "keep"))) (EVar "guards"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))))
(DFunDef false "refoldArm" ((PVar "keep") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldGuard") (EVar "keep"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "refoldGuard" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "refoldGuard" ((PVar "keep") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DFunDef false "refoldGuard" ((PVar "keep") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DTypeSig false "refoldField" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "refoldField" ((PVar "keep") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "e"))))
(DTypeSig false "isSomeLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))
(DFunDef false "isSomeLoc" ((PCon "Some" PWild)) (EVar "True"))
(DFunDef false "isSomeLoc" ((PCon "None")) (EVar "False"))
(DTypeSig true "lowerProgramEmitWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))
(DFunDef false "lowerProgramEmitWith" ((PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "wholeProgramConfig")) (EVar "facts")) (EListLit)) (EVar "prog")))
(DTypeSig true "wholeProgramConfig" (TyCon "PassConfig"))
(DFunDef false "wholeProgramConfig" () (ERecordUpdate (EVar "defaultPassConfig") ((fa "wholeProgram" (EVar "True")))))
(DTypeSig true "lowerProgramEmitChecked" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))))
(DFunDef false "lowerProgramEmitChecked" ((PVar "config") (PVar "facts") (PVar "pins") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitConfigured") (EVar "config")) (EVar "facts")) (EVar "pins")) (EVar "prog"))))
(DTypeSig true "lowerProgramEmitConfigured" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun"))))))
(DFunDef false "lowerProgramEmitConfigured" ((PVar "config")) (EApp (EApp (EApp (EVar "lowerProgramEmitPasses") (EVar "emitPasses")) (EVar "config")) (EVar "noLinkedRows")))
(DTypeSig true "lowerProgramEmitLinked" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))))
(DFunDef false "lowerProgramEmitLinked" ((PVar "linked") (PVar "config") (PVar "facts") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitPasses") (EVar "emitPasses")) (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False"))))) (EVar "linked")) (EVar "facts")) (EListLit)) (EVar "prog"))))
(DTypeSig true "lowerProgramEmitReported" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "PassRun") (TyCon "String")))))))
(DFunDef false "lowerProgramEmitReported" ((PVar "config") (PVar "facts") (PVar "pins") (PVar "prog")) (EBlock (DoLet false false (PVar "report") (EApp (EVar "Ref") (ELit (LString "[dictionary-specialization v1]\nskipped: untyped-lowering\n[/dictionary-specialization]")))) (DoLet false true (PVar "specialize") (ELam ((PVar "excluded")) (ELam ((PVar "p")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "text")) (EApp (EApp (EApp (EVar "specializeWithReport") (EVar "defaultSpecializeBudget")) (EVar "excluded")) (EVar "p"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "report")) (EVar "text"))) (DoExpr (EVar "out")))))) (DoLet false false (PVar "run") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitPasses") (EApp (EVar "emitPassesWith") (EVar "specialize"))) (EVar "config")) (EVar "noLinkedRows")) (EVar "facts")) (EVar "pins")) (EVar "prog"))) (DoExpr (ETuple (EVar "run") (EUnOp "!" (EVar "report"))))))
(DTypeSig false "lowerProgramEmitPasses" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyFun (TyCon "PassConfig") (TyFun (TyCon "LinkedRows") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun"))))))))
(DFunDef false "lowerProgramEmitPasses" ((PVar "passes") (PVar "config") (PVar "linked") (PVar "facts") (PVar "pins") (PVar "prog")) (EBlock (DoLet false false (PVar "sited") (EApp (EApp (EApp (EVar "siteTrapCalls") (EVar "facts")) (EVar "linked")) (EVar "prog"))) (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EFieldAccess (EVar "facts") "pfDispositions")) (EVar "pins")) (EVar "linked")) (EVar "sited"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPassCtx") (EVar "config")) (EVar "linked")) (EVar "facts")) (EVar "sited")) (EVar "prog")) (EVar "lowered"))) (EVar "passes")) (EVar "lowered")))))
(DTypeSig false "emitPassCtx" (TyFun (TyCon "PassConfig") (TyFun (TyCon "LinkedRows") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "PassCtx"))))))))
(DFunDef false "emitPassCtx" ((PVar "config") (PVar "linked") (PVar "facts") (PVar "sited") (PVar "prog") (PCon "CProgram" PWild PWild PWild (PVar "entries") PWild PWild)) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "sited")) (fa "pcLowering" (EMatch (EFieldAccess (EVar "facts") "pfDispositions") (arm (PCon "Some" PWild) () (EVar "TypedLowering")) (arm (PCon "None") () (EVar "UntypedLowering")))) (fa "pcFieldOrders" (EApp (EVar "declaredRecordFieldOrders") (EVar "prog"))) (fa "pcNoInline" (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "prog")) (EFieldAccess (EVar "config") "noInline"))) (fa "pcWholeProgram" (EFieldAccess (EVar "config") "wholeProgram")) (fa "pcInterpreted" (EFieldAccess (EVar "config") "interpreted")) (fa "pcJitted" (EFieldAccess (EVar "config") "jitted")) (fa "pcClosedRoots" (EFieldAccess (EVar "config") "closedRoots")) (fa "pcLinked" (EVar "linked")) (fa "pcEntries" (EVar "entries")))))
(DTypeSig true "lowerUnit" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "CProgram") (TyCon "CProgram")))))))
(DFunDef false "lowerUnit" ((PVar "linked") (PVar "config") (PVar "facts") (PVar "prog")) (EBlock (DoLet false false (PVar "unitConfig") (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False"))))) (DoLet false false (PVar "sited") (EApp (EApp (EApp (EVar "siteTrapCalls") (EVar "facts")) (EVar "linked")) (EVar "prog"))) (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EFieldAccess (EVar "facts") "pfDispositions")) (EListLit)) (EVar "linked")) (EVar "sited"))) (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPassCtx") (EVar "unitConfig")) (EVar "linked")) (EVar "facts")) (EVar "sited")) (EVar "prog")) (EVar "lowered"))) (DoLet false false (PTuple (PVar "optimising") (PVar "preparing")) (EApp (EApp (EApp (EVar "passesUpTo") (ELit (LString "direct-sole-impl"))) (EVar "emitPasses")) (EListLit))) (DoLet false false (PVar "optimised") (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "unitConfig")) (EVar "ctx")) (EVar "optimising")) (EVar "lowered")))) (DoExpr (ETuple (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "unitConfig")) (EVar "ctx")) (EVar "preparing")) (EVar "optimised"))) (EVar "optimised")))))
(DTypeSig false "passesUpTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))) (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))))))
(DFunDef false "passesUpTo" (PWild (PList) (PVar "before")) (ETuple (EApp (EVar "reverseL") (EVar "before")) (EListLit)))
(DFunDef false "passesUpTo" ((PVar "name") (PCons (PVar "pass") (PVar "rest")) (PVar "before")) (EIf (EBinOp "==" (EFieldAccess (EVar "pass") "passName") (EVar "name")) (ETuple (EApp (EVar "reverseL") (EVar "before")) (EBinOp "::" (EVar "pass") (EVar "rest"))) (EApp (EApp (EApp (EVar "passesUpTo") (EVar "name")) (EVar "rest")) (EBinOp "::" (EVar "pass") (EVar "before")))))
(DTypeSig false "emitDeclFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins")) (TyFun (TyCon "LinkedRows") (TyCon "DeclFacts"))))))
(DFunDef false "emitDeclFacts" ((PVar "facts") (PVar "decls") (PVar "symbols") (PVar "linked")) (EBlock (DoLet false false (PVar "reqs") (EApp (EVar "instanceReqCounts") (EVar "decls"))) (DoLet false false (PVar "table") (EApp (EApp (EVar "optionOr") (EVar "emptyDispositionTable")) (EFieldAccess (EVar "facts") "pfDispositions"))) (DoLet false false (PVar "declared") (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit")) (EApp (EVar "declaredIfaceWords") (EVar "decls")) (EListLit))) (DoLet false false (PVar "words") (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "ifaceWordOfKey")) (EApp (EVar "omKeys") (EVar "reqs"))) (EVar "declared"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "withLinkedRows") (EVar "linked")) (ERecordCreate "DeclFacts" ((fa "factSymbolOrigins" (EVar "symbols")) (fa "factInitOrder" (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerInitOrders") (EVar "symbols"))) (EFieldAccess (EVar "facts") "pfInitOrders"))) (fa "factRequires" (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "reqs")))))) (EApp (EVar "omKeys") (EVar "reqs")))) (fa "factSupers" (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (ETuple (EVar "w") (EApp (EApp (EVar "ifaceSuperCount") (EVar "w")) (EVar "table"))))) (EVar "words"))) (fa "factBinders" (EListLit)) (fa "factMethodResults" (EApp (EVar "methodResultFacts") (EVar "decls"))) (fa "factEntryOutcome" (EApp (EVar "entryFact") (EVar "facts"))) (fa "factExterns" (EVar "omEmpty")) (fa "factManifests" (EFieldAccess (EVar "facts") "pfManifests")) (fa "factLinked" (EVar "noLinkedRows")) (fa "factConstructors" (EVar "None"))))))))
(DTypeSig false "declaredIfaceWords" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredIfaceWords" ((PVar "decls")) (ELetGroup ((lgb "wordOf" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "wordOf") (EVar "d"))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o"))) true)) (EListLit (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName")))) (clause (PWild) (EListLit)))) (EApp (EApp (EDictApp "flatMap") (EVar "wordOf")) (EVar "decls"))))
(DTypeSig false "lowerInitOrders" (TyFun (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "lowerInitOrders" ((PCon "None") PWild) (EApp (EVar "panic") (ELit (LString "internal error: a carried initialisation order without symbol origins"))))
(DFunDef false "lowerInitOrders" ((PCon "Some" (PVar "symbols")) (PVar "orders")) (EBlock (DoLet false false (PVar "functions") (EFieldAccess (EVar "symbols") "functions")) (DoLet false false (PVar "byOrigin") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "functions")) (arm (PCon "Some" (PAs "origin" (PCon "ModuleOrigin" PWild PWild))) () (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "originKey") (EVar "origin"))) (EVar "name")) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "omKeys") (EVar "functions")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "names"))) (ETuple (EVar "mid") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "src")) (EApp (EApp (EVar "omLookup") (EApp (EVar "originKey") (EApp (EApp (EVar "ModuleOrigin") (EVar "mid")) (EVar "src")))) (EVar "byOrigin")))) (EVar "names"))))) (EVar "orders")))))
(DTypeSig false "entryFact" (TyFun (TyCon "ProgramFacts") (TyApp (TyCon "Option") (TyCon "EntryFact"))))
(DFunDef false "entryFact" ((PVar "facts")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "outcome")) (ERecordCreate "EntryFact" ((fa "entryMainIsUnit" (EFieldAccess (EVar "outcome") "eoMainIsUnit")) (fa "entryMainIsFloat" (EFieldAccess (EVar "outcome") "eoMainIsFloat")))))) (EFieldAccess (EVar "facts") "pfEntryOutcome")))
(DTypeSig false "withDeclFacts" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "withDeclFacts" ((PVar "facts") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") PWild)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "cprogramSymbolOrigins" (TyFun (TyCon "CProgram") (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins"))))
(DFunDef false "cprogramSymbolOrigins" ((PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts"))) (EFieldAccess (EVar "facts") "factSymbolOrigins"))
(DTypeSig false "projectOrigins" (TyFun (TyCon "SymbolOrigins") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "CoreSymbolOrigins"))))))
(DFunDef false "projectOrigins" ((PVar "origins") (PVar "groups") (PVar "constructors") (PVar "impls")) (ERecordCreate "CoreSymbolOrigins" ((fa "functions" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") PWild PWild (PVar "bid"))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EVar "functionOrigin") (EVar "origins")) (EVar "bid")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting Core function"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "groups"))) (fa "constructors" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "name") (PVar "owner"))) (EBlock (DoLet false false (PVar "sourceRows") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "symbol origin: missing constructor owner"))) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EFieldAccess (EVar "origins") "constructors")))) (DoLet false false (PVar "origin") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "symbol origin: missing constructor"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "sourceRows")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "owner")) (EVar "acc")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "old")) () (EIf (EBinOp "==" (EVar "old") (EVar "origin")) (EVar "acc") (EApp (EVar "panic") (ELit (LString "symbol origin: conflicting Core constructor"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "owner")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "origin")) (EVar "rows"))) (EVar "acc")))))))) (EVar "omEmpty")) (EVar "constructors"))) (fa "impls" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "entry")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EVar "entry"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "origins") "impls")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "mid")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "impls"))))))
(DTypeSig false "stampBinders" (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "stampBinders" ((PVar "lowering") (PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "Ref") (EVar "BM.empty"))) (DoLet false false (PVar "stamped") (EApp (EApp (EVar "mapProgramBinders") (EApp (EApp (EApp (EVar "stampVisit") (EVar "lowering")) (EVar "table")) (EVar "rows"))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "withBinderRows") (EApp (EVar "BM.values") (EUnOp "!" (EVar "rows")))) (EVar "stamped")))))
(DTypeSig true "stampUntypedBindersWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampUntypedBindersWith" ((PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EVar "stampBinders") (EVar "UntypedLowering")) (EFieldAccess (EVar "facts") "pfBinders")) (EVar "prog")))
(DData Private "Lowering" () ((variant "TypedLowering" (ConPos)) (variant "UntypedLowering" (ConPos))) ())
(DTypeSig false "stampVisit" (TyFun (TyCon "Lowering") (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "BinderRow"))) (TyFun (TyCon "BinderSite") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyCon "BinderId"))))))))
(DFunDef false "stampVisit" ((PVar "lowering") (PVar "table") (PVar "rows") (PVar "site") (PVar "x") (PAs "bid" (PCon "BinderId" PWild (PVar "n")))) (EIf (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EVar "row")) (EUnOp "!" (EVar "rows"))))) (arm (PCon "None") () (EMatch (EVar "lowering") (arm (PCon "TypedLowering") () (ELit LUnit)) (arm (PCon "UntypedLowering") () (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "n")) (EApp (EApp (EApp (EVar "untypedRow") (EVar "bid")) (EVar "x")) (EVar "site"))) (EUnOp "!" (EVar "rows"))))))))) (DoExpr (EVar "bid"))) (EBlock (DoLet false false (PVar "fresh") (EApp (EVar "freshBinderId") (ELit (LString "")))) (DoLet false false (PVar "ord") (EApp (EVar "binderOrdinal") (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "rows")) (EApp (EApp (EApp (EVar "BM.insert") (EVar "ord")) (EApp (EApp (EApp (EVar "mintedRow") (EVar "fresh")) (EVar "x")) (EVar "site"))) (EUnOp "!" (EVar "rows"))))) (DoExpr (EVar "fresh")))))
(DTypeSig false "mintedRow" (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "BinderSite") (TyCon "BinderRow")))))
(DFunDef false "mintedRow" ((PVar "bid") (PVar "x") (PCon "PatternBinder" (PVar "hint"))) (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EMatch (EVar "hint") (arm (PCon "Some" (PVar "rhs")) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EApp (EVar "obviousRuntimeType") (EVar "rhs")))) (arm (PCon "None") () (EVar "RTValue")))) (fa "brReturns" (EVar "None")) (fa "brSigned" (EVar "False")))))
(DFunDef false "mintedRow" ((PVar "bid") (PVar "x") (PCon "FunctionBinder" (PVar "clauses"))) (EBlock (DoLet false false (PVar "ret") (EMatch (EVar "clauses") (arm (PList (PCon "CClause" PWild (PVar "body"))) () (EApp (EApp (EVar "optionOr") (EVar "RTValue")) (EApp (EVar "obviousRuntimeType") (EVar "body")))) (arm PWild () (EVar "RTValue")))) (DoLet false false (PVar "self") (EIf (EApp (EApp (EVar "allList") (EVar "clauseHasParams")) (EVar "clauses")) (EVar "RTValue") (EVar "ret"))) (DoExpr (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EVar "self")) (fa "brReturns" (EApp (EVar "Some") (EVar "ret"))) (fa "brSigned" (EVar "False")))))))
(DTypeSig false "untypedRow" (TyFun (TyCon "BinderId") (TyFun (TyCon "String") (TyFun (TyCon "BinderSite") (TyCon "BinderRow")))))
(DFunDef false "untypedRow" ((PVar "bid") (PVar "x") (PVar "site")) (ERecordCreate "BinderRow" ((fa "brId" (EVar "bid")) (fa "brName" (EVar "x")) (fa "brType" (EVar "RTValue")) (fa "brReturns" (EMatch (EVar "site") (arm (PCon "FunctionBinder" PWild) () (EApp (EVar "Some") (EVar "RTValue"))) (arm (PCon "PatternBinder" PWild) () (EVar "None")))) (fa "brSigned" (EVar "False")))))
(DTypeSig false "cprogramCtorTypes" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "cprogramCtorTypes" ((PCon "CProgram" PWild PWild (PVar "ctorTypes") PWild PWild PWild)) (EVar "ctorTypes"))
(DData Private "PassCtx" () ((variant "PassCtx" (ConNamed (field "pcFacts" (TyCon "ProgramFacts")) (field "pcDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "pcSited" (TyApp (TyCon "List") (TyCon "Decl"))) (field "pcLowering" (TyCon "Lowering")) (field "pcFieldOrders" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "pcNoInline" (TyApp (TyCon "List") (TyCon "String"))) (field "pcWholeProgram" (TyCon "Bool")) (field "pcInterpreted" (TyCon "Bool")) (field "pcJitted" (TyCon "Bool")) (field "pcClosedRoots" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "pcLinked" (TyCon "LinkedRows")) (field "pcEntries" (TyApp (TyCon "List") (TyCon "CImplEntry")))))) ())
(DTypeSig false "namedPass" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "PassCtx") (TyFun (TyCon "CProgram") (TyCon "CProgram"))) (TyApp (TyCon "CorePass") (TyCon "PassCtx")))))
(DFunDef false "namedPass" ((PVar "passName") (PVar "f")) (ERecordCreate "CorePass" ((fa "passName" (EVar "passName")) (fa "passRun" (EVar "f")))))
(DTypeSig false "programOrPanic" (TyFun (TyCon "PassRun") (TyCon "CProgram")))
(DFunDef false "programOrPanic" ((PVar "run")) (EMatch (EFieldAccess (EVar "run") "faults") (arm (PList) () (EFieldAccess (EVar "run") "program")) (arm (PCons (PVar "fault") PWild) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "core pass ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultPass"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "faultMessage"))) (ELit (LString "")))))))
(DTypeSig false "interpPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "interpPasses" () (EBinOp "::" (EApp (EApp (EVar "namedPass") (ELit (LString "refold-lets"))) (ELam (PWild (PVar "p")) (EApp (EApp (EVar "refoldProgram") (EVar "noLetCheck")) (EVar "p")))) (EVar "finishPasses")))
(DTypeSig false "emitPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "emitPasses" () (EApp (EVar "emitPassesWith") (EVar "specializeDictionaries")))
(DTypeSig false "emitPassesWith" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))) (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx")))))
(DFunDef false "emitPassesWith" ((PVar "specialize")) (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "decl-facts"))) (ELam ((PVar "c") (PVar "p")) (EApp (EVar "withConstructorPlan") (EApp (EApp (EVar "withDeclFacts") (EApp (EApp (EApp (EApp (EVar "emitDeclFacts") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcSited")) (EApp (EVar "cprogramSymbolOrigins") (EVar "p"))) (EFieldAccess (EVar "c") "pcLinked"))) (EVar "p"))))) (EApp (EApp (EVar "namedPass") (ELit (LString "reach"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "closedReach") (EVar "c")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "record-patterns"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EVar "rewriteProgramRecPats") (EFieldAccess (EVar "c") "pcFieldOrders")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "refold-lets"))) (ELam (PWild (PVar "p")) (EApp (EApp (EVar "refoldProgram") (EApp (EVar "patCanMiss") (EApp (EVar "siblingTable") (EApp (EVar "cprogramCtorTypes") (EVar "p"))))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "take-lambda-params"))) (ELam (PWild (PVar "p")) (EApp (EVar "takeLambdaParams") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "saturate-extern-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "saturateExternCalls") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "specialize-dictionaries"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "specialize") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "rename-capturing-locals"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "renameCapturingLocals")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "inline-trivial-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "inlineTrivialCalls") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "propagate-literal-globals"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "propagateLiteralGlobals") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "inline-small-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EApp (EApp (EVar "inlineCallsFor") (EApp (EVar "inlineReach") (EVar "c"))) (EFieldAccess (EVar "c") "pcNoInline")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "simplify"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "simplifyProgram") (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "split-wrapped-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeOnly") (EVar "c")) (EApp (EVar "splitWrappedFunctions") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "specialize-static-args"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EVar "specializeStaticArgs") (EFieldAccess (EVar "c") "pcNoInline"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "reinline-small-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EApp (EApp (EVar "inlineCallsFor") (EApp (EVar "inlineReach") (EVar "c"))) (EFieldAccess (EVar "c") "pcNoInline")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "resimplify"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "unlessJitted") (EVar "c")) (EApp (EVar "simplifyProgram") (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders"))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "rewrap-forwards"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "nativeOnly") (EVar "c")) (EVar "rewrapForwards")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "resaturate-extern-calls"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "saturateExternCalls") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "direct-sole-impl"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EApp (EVar "wholeProgramOnly") (EFieldAccess (EVar "c") "pcWholeProgram")) (EApp (EVar "directSoleImpl") (EFieldAccess (EVar "c") "pcEntries")))) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "lift-local-functions"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "liftLocalFunctions")) (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "site-generic-int"))) (ELam ((PVar "c") (PVar "p")) (EIf (EFieldAccess (EVar "c") "pcInterpreted") (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EApp (EVar "siteGenericInt") (EFieldAccess (EVar "c") "pcWholeProgram"))) (EVar "p"))))) (EApp (EApp (EVar "namedPass") (ELit (LString "mark-static-data"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (ELam ((PVar "q")) (EApp (EApp (EVar "markStaticData") (EApp (EVar "planConstructors") (EVar "q"))) (EVar "q")))) (EVar "p"))))) (EVar "finishPasses")) (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "lower-externs"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "lowerExterns") (EFieldAccess (EVar "c") "pcFacts")) (EFieldAccess (EVar "c") "pcDecls")) (EVar "p")))))))
(DTypeSig false "closedReach" (TyFun (TyCon "PassCtx") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "closedReach" ((PVar "c") (PVar "p")) (EMatch (EFieldAccess (EVar "c") "pcClosedRoots") (arm (PCon "Some" (PVar "roots")) () (EApp (EApp (EVar "reachProgram") (EVar "roots")) (EVar "p"))) (arm (PCon "None") () (EVar "p"))))
(DTypeSig false "wholeProgramOnly" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "wholeProgramOnly" ((PCon "True") (PVar "f") (PVar "p")) (EApp (EVar "f") (EVar "p")))
(DFunDef false "wholeProgramOnly" ((PCon "False") PWild (PVar "p")) (EVar "p"))
(DTypeSig false "typedOnly" (TyFun (TyCon "Lowering") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "typedOnly" ((PCon "TypedLowering") (PVar "f") (PVar "p")) (EApp (EVar "f") (EVar "p")))
(DFunDef false "typedOnly" ((PCon "UntypedLowering") PWild (PVar "p")) (EVar "p"))
(DTypeSig false "unlessJitted" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "unlessJitted" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EFieldAccess (EVar "c") "pcJitted") (EVar "p") (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p"))))
(DTypeSig false "nativeOnly" (TyFun (TyCon "PassCtx") (TyFun (TyFun (TyCon "CProgram") (TyCon "CProgram")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "nativeOnly" ((PVar "c") (PVar "f") (PVar "p")) (EIf (EApp (EVar "wrapsFunctions") (EVar "c")) (EApp (EApp (EApp (EVar "typedOnly") (EFieldAccess (EVar "c") "pcLowering")) (EVar "f")) (EVar "p")) (EVar "p")))
(DTypeSig false "wrapsFunctions" (TyFun (TyCon "PassCtx") (TyCon "Bool")))
(DFunDef false "wrapsFunctions" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EFieldAccess (EVar "c") "pcWholeProgram") (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "c") "pcLinked") "linkedUnit"))) (EApp (EVar "not") (EFieldAccess (EVar "c") "pcInterpreted"))) (EApp (EVar "not") (EFieldAccess (EVar "c") "pcJitted"))))
(DTypeSig false "inlineReach" (TyFun (TyCon "PassCtx") (TyCon "InlineReach")))
(DFunDef false "inlineReach" ((PVar "c")) (EIf (EFieldAccess (EVar "c") "pcInterpreted") (EVar "EverySmallCall") (EIf (EApp (EVar "wrapsFunctions") (EVar "c")) (EVar "ThroughWrappers") (EVar "PayingCalls"))))
(DTypeSig true "emitPassNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "emitPassNames" () (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "passName"))) (EVar "emitPasses")))
(DTypeSig false "finishPasses" (TyApp (TyCon "List") (TyApp (TyCon "CorePass") (TyCon "PassCtx"))))
(DFunDef false "finishPasses" () (EListLit (EApp (EApp (EVar "namedPass") (ELit (LString "eta-saturate"))) (ELam (PWild (PVar "p")) (EApp (EVar "etaSaturateProgram") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "call-modes"))) (ELam (PWild (PVar "p")) (EApp (EVar "stampCallModes") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "tail-sites"))) (ELam (PWild (PVar "p")) (EApp (EVar "markTailSites") (EVar "p")))) (EApp (EApp (EVar "namedPass") (ELit (LString "binder-stamps"))) (ELam ((PVar "c") (PVar "p")) (EApp (EApp (EApp (EVar "stampBinders") (EFieldAccess (EVar "c") "pcLowering")) (EFieldAccess (EFieldAccess (EVar "c") "pcFacts") "pfBinders")) (EVar "p"))))))
(DData Public "ArityEnv" () ((variant "ArityEnv" (ConPos (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))) ())
(DTypeAlias true "CallScope" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Int"))))
(DTypeSig true "programArities" (TyFun (TyCon "CProgram") (TyCon "ArityEnv")))
(DFunDef false "programArities" ((PCon "CProgram" (PVar "groups") (PVar "ctors") PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "tables") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedTables")) (DoExpr (EApp (EApp (EApp (EApp (EVar "ArityEnv") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "bindArityRow")) (EVar "groups"))) (EFieldAccess (EVar "tables") "ltArities"))) (EApp (EApp (EVar "omFromPairs") (EVar "ctors")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "entryArityRow")) (EVar "impls"))) (EFieldAccess (EVar "tables") "ltEntries"))) (EApp (EApp (EVar "leastEntryArities") (EVar "impls")) (EFieldAccess (EVar "tables") "ltLeast"))))))
(DTypeSig false "bindArityRow" (TyFun (TyCon "CBind") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "bindArityRow" ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (ETuple (EVar "name") (EApp (EVar "clausesArity") (EVar "clauses"))))
(DTypeSig false "clausesArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "clausesArity" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "clausesArity" ((PList)) (ELit (LInt 0)))
(DTypeSig true "entryArityRow" (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "entryArityRow" ((PVar "ent")) (ETuple (EApp (EApp (EVar "entryArityKey") (EApp (EVar "implEntryMethodName") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent"))) (EApp (EVar "entryValueArity") (EVar "ent"))))
(DTypeSig false "valueArity" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "valueArity" ((PVar "pats")) (EBinOp "-" (EApp (EVar "listLen") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))
(DTypeSig false "leastEntryArities" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "leastEntryArities" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "leastEntryArities" ((PCons (PVar "ent") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PTuple PWild (PVar "n")) (EApp (EVar "entryArityRow") (EVar "ent"))) (DoLet false false (PVar "m") (EApp (EVar "implEntryMethodName") (EVar "ent"))) (DoLet false false (PVar "least") (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "acc")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EMethodRef "min") (EVar "k")) (EVar "n"))) (arm (PCon "None") () (EVar "n")))) (DoExpr (EApp (EApp (EVar "leastEntryArities") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EVar "least")) (EVar "acc"))))))
(DTypeSig false "implEntryMethodName" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryMethodName" ((PCon "CImplEntry" (PVar "m") PWild PWild PWild)) (EVar "m"))
(DTypeSig true "definedArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "definedArityOf" ((PAs "env" (PCon "ArityEnv" PWild PWild (PVar "entries") PWild)) (PVar "scope") (PVar "expr")) (ELetGroup ((lgb "go" (clause ((PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "scope")) (arm (PCon "Some" (PVar "local")) () (EVar "local")) (arm (PCon "None") () (EApp (EApp (EVar "globalArityOf") (EVar "env")) (EVar "x"))))) (clause ((PCon "CMethod" (PVar "name") (PCon "MethodEvidence" PWild PWild (PCon "RKey" (PVar "key") PWild PWild) PWild PWild))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryArityKey") (EVar "name")) (EVar "key"))) (EVar "entries"))) (clause ((PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "lessDicts") (EApp (EVar "listLen") (EVar "routes"))) (EApp (EVar "go") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))))) (clause ((POr (PCon "CMethod" PWild PWild) (PCon "CLit" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CStatic" PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "expr"))))
(DTypeSig false "lessDicts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lessDicts" ((PVar "n") (PCon "Some" (PVar "k"))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (EVar "n"))))
(DFunDef false "lessDicts" (PWild (PCon "None")) (EVar "None"))
(DTypeSig false "globalArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "globalArityOf" ((PAs "env" (PCon "ArityEnv" PWild (PVar "ctors") PWild PWild)) (PVar "x")) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EVar "topArityOf") (EVar "env")) (EVar "x"))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "ctors")))) (EApp (EApp (EVar "topArityOf") (EVar "env")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x")))))
(DTypeSig false "topArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "topArityOf" ((PCon "ArityEnv" (PVar "top") PWild PWild PWild) (PVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "top")))
(DTypeSig true "callModeFor" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "CallMode"))))
(DFunDef false "callModeFor" ((PCon "None") PWild) (EVar "CallDynamic"))
(DFunDef false "callModeFor" ((PCon "Some" (PVar "k")) (PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "k")) (EVar "CallExact") (EIf (EBinOp "<" (EVar "n") (EVar "k")) (EApp (EVar "CallPartial") (EBinOp "-" (EVar "k") (EVar "n"))) (EApp (EVar "CallOver") (EBinOp "-" (EVar "n") (EVar "k"))))))
(DTypeSig true "bindLetScope" (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CallScope") (TyCon "CallScope")))))
(DFunDef false "bindLetScope" ((PCon "PVar" (PVar "x") PWild PWild) (PCon "CLam" (PAs "ps" (PCons PWild PWild)) PWild) (PVar "s")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "Some") (EApp (EVar "listLen") (EVar "ps")))) (EVar "s")))
(DFunDef false "bindLetScope" ((PVar "pat") PWild (PVar "s")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "s")))
(DTypeSig true "bindPatScope" (TyFun (TyCon "Pat") (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindPatScope" ((PVar "pat") (PVar "s")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "None")) (EVar "acc")))) (EVar "s")) (EApp (EVar "patBinders") (EVar "pat"))))
(DTypeSig true "bindPatsScope" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindPatsScope" ((PList) (PVar "s")) (EVar "s"))
(DFunDef false "bindPatsScope" ((PCons (PVar "p") (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "bindPatsScope") (EVar "rest")) (EApp (EApp (EVar "bindPatScope") (EVar "p")) (EVar "s"))))
(DTypeSig true "bindGroupScope" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindGroupScope" ((PList) (PVar "s")) (EVar "s"))
(DFunDef false "bindGroupScope" ((PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "bindGroupScope") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EApp (EVar "clausesArity") (EVar "clauses")))) (EVar "s"))))
(DData Private "EtaEnv" () ((variant "EtaEnv" (ConNamed (field "etaArities" (TyCon "ArityEnv")) (field "etaWork" (TyCon "OccurrenceWork"))))) ())
(DTypeSig false "etaSaturateProgram" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "etaSaturateProgram" ((PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "env") (ERecordCreate "EtaEnv" ((fa "etaArities" (EApp (EVar "programArities") (EVar "prog"))) (fa "etaWork" (EApp (EVar "occurrenceWork") (EVar "prog")))))) (DoLet false false (PVar "expanded") (EApp (EApp (EMethodRef "map") (ELam ((PVar "ent")) (ETuple (EVar "ent") (EApp (EApp (EVar "etaEntry") (EVar "env")) (EVar "ent"))))) (EVar "impls"))) (DoLet false false (PVar "split") (EApp (EApp (EApp (EVar "splitEntryGroups") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "expanded"))) (EVar "omEmpty")) (EVar "omEmpty"))) (DoLet false false (PVar "merged") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "pickMerged") (EVar "env")) (EVar "split"))) (EVar "expanded"))) (DoLet false false (PVar "stillSplit") (EApp (EApp (EApp (EVar "splitEntryGroups") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "merged"))) (EVar "omEmpty")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EApp (EVar "etaBind") (EVar "env"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EApp (EVar "keepWholeGroup") (EVar "stillSplit"))) (EVar "merged"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "takeLambdaParams" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "takeLambdaParams" ((PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "canMiss") (EApp (EVar "patCanMiss") (EApp (EVar "siblingTable") (EApp (EVar "cprogramCtorTypes") (EVar "prog"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EApp (EVar "takeBindLambda") (EVar "canMiss"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "takeBindLambda" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "takeBindLambda" ((PVar "canMiss") (PAs "b" (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PCon "CLam" (PAs "params" (PCons PWild PWild)) (PVar "body")))) (PVar "site") (PVar "bid")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "main"))) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EApp (EVar "listLen") (EVar "pats")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "canMiss")) (EVar "params")))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EVar "params"))) (EVar "body")))) (EVar "site")) (EVar "bid")) (EVar "b")))
(DFunDef false "takeBindLambda" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "pickMerged" (TyFun (TyCon "EtaEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry"))))))
(DFunDef false "pickMerged" ((PVar "env") (PVar "split") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "entryArityRow") (EVar "before")))) (EVar "split")) (ETuple (EVar "before") (EApp (EApp (EVar "etaEntry") (EVar "env")) (EApp (EVar "mergeEntryLambda") (EVar "before")))) (ETuple (EVar "before") (EVar "after"))))
(DTypeSig false "keepWholeGroup" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyCon "CImplEntry"))))
(DFunDef false "keepWholeGroup" ((PVar "split") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "entryArityRow") (EVar "before")))) (EVar "split")) (EVar "before") (EVar "after")))
(DTypeSig false "mergeEntryLambda" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "mergeEntryLambda" ((PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "pats2") (PVar "body2")) (EApp (EApp (EApp (EVar "mergeTailLambda") (EVar "declared")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2"))))))
(DFunDef false "mergeEntryLambda" ((PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PTuple (PVar "pats2") (PVar "body2")) (EApp (EApp (EApp (EVar "mergeTailLambda") (EVar "declared")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2"))))))
(DTypeSig false "mergeTailLambda" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "mergeTailLambda" ((PVar "declared") (PVar "pats") (PAs "body" (PCon "CLam" (PAs "lamPats" (PCons PWild PWild)) (PVar "inner")))) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EBinOp "+" (EApp (EVar "valueArity") (EVar "pats")) (EApp (EVar "listLen") (EVar "lamPats"))) (EVar "declared")) (EApp (EApp (EVar "allList") (EApp (EVar "isFreshVarPat") (EVar "bound"))) (EVar "lamPats"))) (EApp (EApp (EApp (EVar "mergeTailLambda") (EVar "declared")) (EBinOp "++" (EVar "pats") (EVar "lamPats"))) (EVar "inner")) (ETuple (EVar "pats") (EVar "body"))))))
(DFunDef false "mergeTailLambda" (PWild (PVar "pats") (PVar "body")) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig false "isFreshVarPat" (TyFun (TyCon "CallScope") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isFreshVarPat" ((PVar "bound") (PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound"))))
(DFunDef false "isFreshVarPat" (PWild PWild) (EVar "False"))
(DTypeSig false "splitEntryGroups" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "splitEntryGroups" ((PList) PWild (PVar "split")) (EVar "split"))
(DFunDef false "splitEntryGroups" ((PCons (PVar "ent") (PVar "rest")) (PVar "seen") (PVar "split")) (EBlock (DoLet false false (PTuple (PVar "key") (PVar "n")) (EApp (EVar "entryArityRow") (EVar "ent"))) (DoLet false false (PVar "split2") (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")) (arm (PCon "Some" (PVar "k")) () (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EVar "split") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "split")))) (arm (PCon "None") () (EVar "split")))) (DoExpr (EApp (EApp (EApp (EVar "splitEntryGroups") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "n")) (EVar "seen"))) (EVar "split2")))))
(DTypeSig false "etaBind" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "etaBind" ((PVar "env") (PAs "b" (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) (PVar "site") (PVar "bid")))) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EIf (EBinOp ">" (EVar "missing") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "etaClause") (EVar "missing")) (EVar "pats")) (EVar "body")))) (EVar "site")) (EVar "bid")) (EVar "b")))))
(DFunDef false "etaBind" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "etaEntry" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "etaEntry" ((PVar "env") (PAs "ent" (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "etaEntryClause") (EVar "env")) (EVar "declared")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PCon "CClause" (PVar "pats2") (PVar "body2"))) () (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2")))) (arm (PCon "None") () (EVar "ent"))))
(DFunDef false "etaEntry" ((PVar "env") (PAs "ent" (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "etaEntryClause") (EVar "env")) (EVar "declared")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PCon "CClause" (PVar "pats2") (PVar "body2"))) () (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2")))) (arm (PCon "None") () (EVar "ent"))))
(DTypeSig false "etaEntryClause" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CClause")))))))
(DFunDef false "etaEntryClause" ((PVar "env") (PVar "declared") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "room") (EBinOp "-" (EVar "declared") (EApp (EVar "valueArity") (EVar "pats")))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "min") (EVar "room")) (EVar "wanted"))) (DoExpr (EIf (EBinOp ">" (EVar "missing") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "etaClause") (EVar "missing")) (EVar "pats")) (EVar "body"))) (EVar "None")))))
(DTypeSig false "etaMissing" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PCon "CLet" PWild (PVar "pat") (PVar "rhs") (PVar "body"))) (EIf (EApp (EApp (EApp (EVar "isAtomicArg") (EFieldAccess (EVar "env") "etaWork")) (EVar "scope")) (EVar "rhs")) (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "rhs")) (EVar "scope"))) (EVar "body")) (ELit (LInt 0))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EIf (EApp (EApp (EVar "allList") (EVar "isFunctionBind")) (EVar "binds")) (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindGroupScope") (EVar "binds")) (EVar "scope"))) (EVar "body")) (ELit (LInt 0))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PVar "tailE")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EVar "spineOf") (EVar "tailE"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EApp (EApp (EVar "isAtomicArg") (EFieldAccess (EVar "env") "etaWork")) (EVar "scope"))) (EVar "args")) (EMatch (EApp (EApp (EApp (EVar "etaTargetArity") (EFieldAccess (EVar "env") "etaArities")) (EVar "scope")) (EVar "hd")) (arm (PCon "Some" (PVar "k")) () (EBinOp "-" (EVar "k") (EApp (EVar "listLen") (EVar "args")))) (arm (PCon "None") () (ELit (LInt 0)))) (ELit (LInt 0))))))
(DTypeSig false "etaTargetArity" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "etaTargetArity" ((PCon "ArityEnv" PWild PWild PWild (PVar "least")) PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild))) (EIf (EApp (EVar "isGivenRooted") (EVar "route")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "least")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "etaTargetArity" ((PVar "env") (PVar "scope") (PAs "h" (PCon "CMethod" PWild PWild))) (EApp (EApp (EApp (EVar "definedArityOf") (EVar "env")) (EVar "scope")) (EVar "h")))
(DFunDef false "etaTargetArity" ((PVar "env") (PVar "scope") (PAs "h" (PCon "CDict" PWild PWild))) (EApp (EApp (EApp (EVar "definedArityOf") (EVar "env")) (EVar "scope")) (EVar "h")))
(DFunDef false "etaTargetArity" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "spineOf" (TyFun (TyCon "CExpr") (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "spineOf" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "inner")) (EApp (EVar "spineOf") (EVar "f"))) (DoExpr (ETuple (EVar "hd") (EBinOp "++" (EVar "inner") (EVar "args"))))))
(DFunDef false "spineOf" ((PVar "e")) (ETuple (EVar "e") (EListLit)))
(DTypeSig false "isFunctionBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isFunctionBind" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (EVar "clauseHasParams")) (EVar "clauses")))
(DTypeSig false "clauseHasParams" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "clauseHasParams" ((PCon "CClause" (PVar "pats") PWild)) (EApp (EVar "isNonEmptyL") (EVar "pats")))
(DTypeSig false "etaClause" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CClause")))))
(DFunDef false "etaClause" ((PVar "missing") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EMethodRef "map") (EVar "etaParamName")) (EApp (EApp (EVar "range") (EApp (EVar "listLen") (EVar "pats"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "pats")) (EVar "missing"))))) (DoExpr (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "noDeclLoc")) (EVar "noBinderId")))) (EVar "fresh")))) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))) (EVar "fresh")))))))
(DTypeSig false "etaParamName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "etaParamName" ((PVar "i")) (EBinOp "++" (ELit (LString "$eta_")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig false "applyAtTail" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "applyAtTail" ((PCon "CLet" (PVar "r") (PVar "pat") (PVar "rhs") (PVar "body")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EVar "rhs")) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EVar "args"))))
(DFunDef false "applyAtTail" ((PCon "CLetGroup" (PVar "binds") (PVar "body")) (PVar "args")) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EVar "args"))))
(DFunDef false "applyAtTail" ((PVar "body") (PVar "args")) (EApp (EApp (EVar "mkApp") (EVar "body")) (EVar "args")))
(DTypeSig true "stampCallModes" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "stampCallModes" ((PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "env") (EApp (EVar "programArities") (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsBind") (EVar "env")) (EVar "omEmpty"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EApp (EVar "callsEntry") (EVar "env"))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "callsBind" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "callsBind" ((PVar "env") (PVar "scope") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsClause") (EVar "env")) (EVar "scope"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "callsClause" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "callsClause" ((PVar "env") (PVar "scope") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "scope"))) (EVar "body"))))
(DTypeSig false "callsEntry" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "callsEntry" ((PVar "env") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DFunDef false "callsEntry" ((PVar "env") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DTypeSig false "callsExpr" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild (PVar "tailPos") (PVar "loc")))) (EBlock (DoLet false false (PVar "args2") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "f")) (arm (PCon "CApp" (PVar "hd") (PVar "inner") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callsApp") (EVar "env")) (EVar "scope")) (EVar "hd")) (EBinOp "++" (EVar "inner") (EVar "args2"))) (EVar "tailPos")) (EVar "loc"))) (arm (PVar "hd") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callsApp") (EVar "env")) (EVar "scope")) (EVar "hd")) (EVar "args2")) (EVar "tailPos")) (EVar "loc")))))))
(DFunDef false "callsExpr" (PWild PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "callsExpr" (PWild PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "scope"))) (EVar "body"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "rhs")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EIf (EVar "recF") (EVar "inner") (EVar "scope"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindGroupScope") (EVar "binds")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsBind") (EVar "env")) (EVar "inner"))) (EVar "binds"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsArm") (EVar "env")) (EVar "scope"))) (EVar "arms"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsArm") (EVar "env")) (EVar "scope"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "c"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "t"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "l"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "t") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "x"))) (EVar "t")) (EVar "loc")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "es"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "es"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsField") (EVar "env")) (EVar "scope"))) (EVar "fields"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsField") (EVar "env")) (EVar "scope"))) (EVar "fields"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsField") (EVar "env")) (EVar "scope"))) (EVar "fields"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "es"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "lo"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "lo"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "stmts"))))
(DFunDef false "callsExpr" (PWild PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "r") (PVar "ir") (PVar "mr")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "r")) (EVar "ir")) (EVar "mr"))))
(DFunDef false "callsExpr" (PWild PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))))
(DTypeSig false "callsApp" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyCon "CExpr"))))))))
(DFunDef false "callsApp" ((PVar "env") (PVar "scope") (PVar "hd") (PVar "args") (PVar "tailPos") (PVar "loc")) (EApp (EApp (EApp (EVar "CApp") (EVar "hd")) (EVar "args")) (EApp (EApp (EApp (EVar "CallSite") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EApp (EVar "definedArityOf") (EVar "env")) (EVar "scope")) (EVar "hd"))) (EApp (EVar "listLen") (EVar "args")))) (EVar "tailPos")) (EVar "loc"))))
(DTypeSig false "callsArm" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "callsArm" ((PVar "env") (PVar "scope") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (DoLet false false (PTuple (PVar "guards2") (PVar "bodyScope")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EVar "inner")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards2")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "bodyScope")) (EVar "body"))))))
(DFunDef false "callsArm" ((PVar "env") (PVar "scope") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoLet false false (PTuple (PVar "guards2") PWild) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards2")) (EVar "owner")))))
(DTypeSig false "callsGuards" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CallScope"))))))
(DFunDef false "callsGuards" (PWild (PVar "scope") (PList)) (ETuple (EListLit) (EVar "scope")))
(DFunDef false "callsGuards" ((PVar "env") (PVar "scope") (PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "out")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EVar "scope")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "c"))) (EVar "rest2")) (EVar "out")))))
(DFunDef false "callsGuards" ((PVar "env") (PVar "scope") (PCons (PCon "CGBind" (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "out")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EVar "rest2")) (EVar "out")))))
(DTypeSig false "callsStmts" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "callsStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "rest"))))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "e")) (EVar "scope"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EIf (EVar "recF") (EVar "inner") (EVar "scope"))) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "inner")) (EVar "rest"))))))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "rest"))))
(DTypeSig false "callsField" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CField") (TyCon "CField")))))
(DFunDef false "callsField" ((PVar "env") (PVar "scope") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))))
(DTypeSig true "markTailSites" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "markTailSites" ((PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EVar "tailBind")) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EVar "tailEntry")) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))
(DTypeSig false "tailBind" (TyFun (TyCon "CBind") (TyCon "CBind")))
(DFunDef false "tailBind" ((PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "tailClause")) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "tailClause" (TyFun (TyCon "CClause") (TyCon "CClause")))
(DFunDef false "tailClause" ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EApp (EVar "isNonEmptyL") (EVar "pats"))) (EVar "body"))))
(DTypeSig false "tailEntry" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "tailEntry" ((PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EApp (EVar "isNonEmptyL") (EVar "pats"))) (EVar "body")))))
(DFunDef false "tailEntry" ((PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EApp (EVar "isNonEmptyL") (EVar "pats"))) (EVar "body")))))
(DTypeSig false "tailExpr" (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" (PVar "mode") PWild (PVar "loc")))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "f"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EBinOp "&&" (EVar "tl") (EApp (EVar "not") (EApp (EVar "isPartialMode") (EVar "mode"))))) (EVar "loc"))))
(DFunDef false "tailExpr" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "tailExpr" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "tailExpr" (PWild (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EVar "True")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "rhs"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EVar "tailBind")) (EVar "binds"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "tailArm") (EVar "tl"))) (EVar "arms"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "tailArm") (EVar "tl"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "c"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "t"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e"))))
(DFunDef false "tailExpr" (PWild (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "l"))) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "tailExpr" (PWild (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "tailExpr" (PWild (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "es"))))
(DFunDef false "tailExpr" (PWild (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "es"))))
(DFunDef false "tailExpr" (PWild (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "tailField")) (EVar "fields"))))
(DFunDef false "tailExpr" (PWild (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "tailExpr" (PWild (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EVar "tailField")) (EVar "fields"))))
(DFunDef false "tailExpr" (PWild (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EVar "tailField")) (EVar "fields"))))
(DFunDef false "tailExpr" (PWild (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "es"))))
(DFunDef false "tailExpr" (PWild (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "lo"))) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "tailExpr" (PWild (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "lo"))) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "tailStmts") (EVar "tl")) (EVar "stmts"))))
(DFunDef false "tailExpr" (PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "r") (PVar "ir") (PVar "mr")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "r")) (EVar "ir")) (EVar "mr"))))
(DFunDef false "tailExpr" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e"))))
(DTypeSig true "isPartialMode" (TyFun (TyCon "CallMode") (TyCon "Bool")))
(DFunDef false "isPartialMode" ((PCon "CallPartial" PWild)) (EVar "True"))
(DFunDef false "isPartialMode" ((PCon "CallExact")) (EVar "False"))
(DFunDef false "isPartialMode" ((PCon "CallOver" PWild)) (EVar "False"))
(DFunDef false "isPartialMode" ((PCon "CallDynamic")) (EVar "False"))
(DTypeSig false "tailArm" (TyFun (TyCon "Bool") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "tailArm" ((PVar "tl") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EMethodRef "map") (EVar "tailGuard")) (EVar "guards"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailArm" (PWild (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EApp (EMethodRef "map") (EVar "tailGuard")) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "tailGuard" (TyFun (TyCon "CGuard") (TyCon "CGuard")))
(DFunDef false "tailGuard" ((PCon "CGBool" (PVar "c"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "c"))))
(DFunDef false "tailGuard" ((PCon "CGBind" (PVar "pat") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EVar "pat")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DTypeSig false "tailStmts" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "tailStmts" (PWild (PList)) (EListLit))
(DFunDef false "tailStmts" ((PVar "tl") (PList (PCon "CSExpr" (PVar "e")))) (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e")))))
(DFunDef false "tailStmts" ((PVar "tl") (PCons (PVar "st") (PVar "rest"))) (EBinOp "::" (EApp (EVar "tailStmt") (EVar "st")) (EApp (EApp (EVar "tailStmts") (EVar "tl")) (EVar "rest"))))
(DTypeSig false "tailStmt" (TyFun (TyCon "CStmt") (TyCon "CStmt")))
(DFunDef false "tailStmt" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DFunDef false "tailStmt" ((PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DFunDef false "tailStmt" ((PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DTypeSig false "tailField" (TyFun (TyCon "CField") (TyCon "CField")))
(DFunDef false "tailField" ((PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "e"))))
(DTypeSig false "siteTrapCalls" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "siteTrapCalls" ((PVar "facts") (PVar "linked") (PVar "prog")) (EBlock (DoLet false false (PVar "linkedNames") (EFieldAccess (EFieldAccess (EVar "linked") "linkedTables") "ltArities")) (DoLet false false (PVar "twins") (EApp (EVar "indexTwins") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "linkedNames")))) (EVar "indexTwinNames"))) (EApp (EApp (EVar "topFunNames") (EVar "prog")) (EVar "omEmpty"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "siteTrapDecl") (EVar "facts")) (EVar "twins"))) (EVar "prog")))))
(DTypeSig false "siteTrapDecl" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "siteTrapDecl" ((PVar "facts") (PVar "twins") (PVar "d")) (EBlock (DoLet false false (PVar "binders") (EApp (EVar "declBinders") (EVar "d"))) (DoLet false false (PVar "panicFree") (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "panic"))) (EVar "binders")) (EApp (EApp (EVar "contains") (ELit (LString "panicAt"))) (EVar "binders"))))) (DoExpr (EMatch (EApp (EApp (EVar "mapProg") (EApp (EApp (EApp (EVar "siteTrapExpr") (EVar "facts")) (EVar "panicFree")) (EVar "twins"))) (EListLit (EVar "d"))) (arm (PList (PVar "d2")) () (EVar "d2")) (arm PWild () (EVar "d"))))))
(DTypeSig false "siteTrapExpr" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "siteTrapExpr" (PWild (PVar "panicFree") (PVar "_twins") (PAs "e" (PCon "EApp" (PVar "h") (PVar "m")))) (EIf (EBinOp "&&" (EVar "panicFree") (EApp (EVar "isPanicHead") (EVar "h"))) (EApp (EApp (EApp (EApp (EVar "sitedCall") (EApp (EVar "exprStartLoc") (EVar "e"))) (EApp (EVar "EVar") (ELit (LString "panicAt")))) (EListLit (EVar "m"))) (EVar "e")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "siteTrapExpr" ((PVar "facts") PWild (PVar "twins") (PAs "e" (PCon "EApp" (PCon "EApp" (PVar "h") (PVar "a")) (PVar "i")))) (EMatch (EApp (EApp (EApp (EVar "indexTwinOf") (EVar "facts")) (EVar "twins")) (EVar "h")) (arm (PCon "Some" (PVar "twin")) () (EApp (EApp (EApp (EApp (EVar "sitedCall") (EApp (EVar "exprStartLoc") (EVar "e"))) (EApp (EVar "EVar") (EVar "twin"))) (EListLit (EVar "a") (EVar "i"))) (EVar "e"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "siteTrapExpr" (PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "sitedCall" (TyFun (TyCon "Loc") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "sitedCall" ((PCon "Loc" (PLit (LString "")) PWild PWild PWild PWild) PWild PWild (PVar "orig")) (EVar "orig"))
(DFunDef false "sitedCall" ((PCon "Loc" PWild (PLit (LInt 1)) (PLit (LInt 0)) (PLit (LInt 1)) (PLit (LInt 0))) PWild PWild (PVar "orig")) (EVar "orig"))
(DFunDef false "sitedCall" ((PVar "loc") (PVar "fn") (PVar "args") PWild) (EApp (EApp (EVar "applyAll") (EApp (EApp (EVar "EApp") (EVar "fn")) (EApp (EVar "siteLiteral") (EVar "loc")))) (EVar "args")))
(DTypeSig false "applyAll" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Expr"))))
(DFunDef false "applyAll" ((PVar "f") (PList)) (EVar "f"))
(DFunDef false "applyAll" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "applyAll") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "rest")))
(DTypeSig false "siteLiteral" (TyFun (TyCon "Loc") (TyCon "Expr")))
(DFunDef false "siteLiteral" ((PCon "Loc" (PVar "f") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EApp (EApp (EVar "applyAll") (EApp (EVar "EVar") (EVar "siteSentinelName"))) (EListLit (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "f"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "line"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "col"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "endLine"))) (EApp (EVar "ELit") (EApp (EVar "LInt") (EVar "endCol"))))))
(DTypeSig false "isPanicHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isPanicHead" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isPanicHead") (EVar "e")))
(DFunDef false "isPanicHead" ((PCon "EVar" (PLit (LString "panic")))) (EVar "True"))
(DFunDef false "isPanicHead" ((PCon "ERef" (PLit (LString "panic")) PWild)) (EVar "True"))
(DFunDef false "isPanicHead" ((PCon "EVarAt" (PLit (LString "panic")) (PCon "AGlobal"))) (EVar "True"))
(DFunDef false "isPanicHead" (PWild) (EVar "False"))
(DTypeSig false "indexTwins" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "indexTwins" ((PVar "names")) (EApp (EApp (EApp (EVar "indexTwinsGo") (EVar "names")) (EVar "indexTwinTable")) (EVar "omEmpty")))
(DTypeSig false "indexTwinTable" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "indexTwinTable" () (EListLit (ETuple (ELit (LString "core::Index|(Array a) Int a|")) (ELit (LString "arrayIndexAt"))) (ETuple (ELit (LString "core::Index|(List a) Int a|")) (ELit (LString "listIndexAt"))) (ETuple (ELit (LString "core::Index|String Int Char|")) (ELit (LString "stringIndexAt")))))
(DTypeSig true "indexTwinNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "indexTwinNames" () (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EApp (EVar "snd") (EVar "t"))))) (EVar "indexTwinTable")))
(DTypeSig false "indexTwinsGo" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "indexTwinsGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "indexTwinsGo" ((PVar "names") (PCons (PTuple (PVar "key") (PVar "twin")) (PVar "rest")) (PVar "acc")) (EMatch (EApp (EApp (EVar "preludeFunName") (EVar "names")) (EVar "twin")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "indexTwinsGo") (EVar "names")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "n")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "indexTwinsGo") (EVar "names")) (EVar "rest")) (EVar "acc")))))
(DTypeSig false "preludeFunName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "preludeFunName" ((PVar "names") (PVar "n")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (EVar "names")) (EApp (EVar "Some") (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")) (EApp (EVar "Some") (EVar "n")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "topFunNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "topFunNames" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "topFunNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "acc"))))
(DFunDef false "topFunNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "topFunNames" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "topFunNames") (EVar "rest")) (EVar "acc")))
(DTypeSig true "noInlineFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "noInlineFnNames" ((PList)) (EListLit))
(DFunDef false "noInlineFnNames" ((PCons (PCon "DAttrib" (PVar "attrs") (PVar "d")) (PVar "rest"))) (EIf (EApp (EVar "hasNoInline") (EVar "attrs")) (EBinOp "++" (EApp (EVar "attribTargetName") (EVar "d")) (EApp (EVar "noInlineFnNames") (EVar "rest"))) (EApp (EVar "noInlineFnNames") (EBinOp "::" (EVar "d") (EVar "rest")))))
(DFunDef false "noInlineFnNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "noInlineFnNames") (EVar "rest")))
(DTypeSig false "hasNoInline" (TyFun (TyApp (TyCon "List") (TyCon "Attr")) (TyCon "Bool")))
(DFunDef false "hasNoInline" ((PList)) (EVar "False"))
(DFunDef false "hasNoInline" ((PCons (PCon "AttrNoInline") PWild)) (EVar "True"))
(DFunDef false "hasNoInline" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasNoInline") (EVar "rest")))
(DTypeSig false "attribTargetName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "attribTargetName" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "attribTargetName") (EVar "d")))
(DFunDef false "attribTargetName" ((PCon "DTypeSig" PWild (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "attribTargetName" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "attribTargetName" (PWild) (EListLit))
(DTypeSig false "indexTwinOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "indexTwinOf" ((PVar "facts") (PVar "twins") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "h"))) (EApp (EVar "go") (EVar "h"))) (clause ((PCon "EMethodAt" (PLit (LString "index")) PWild (PVar "ev"))) (EBlock (DoLet false false (PVar "evidence") (EFieldAccess (EVar "facts") "pfEvidence")) (DoExpr (EMatch (EApp (EApp (EVar "evMethodRoutesIn") (EVar "evidence")) (EVar "ev")) (arm (PTuple PWild PWild (PCon "RKey" (PVar "key") PWild PWild) PWild PWild) () (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "twins"))) (arm PWild () (EVar "None")))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "declBinders" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declBinders" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "implMethodBinders")) (EVar "methods")))
(DFunDef false "declBinders" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodBinders")) (EVar "methods")))
(DFunDef false "declBinders" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBinders") (EVar "d")))
(DFunDef false "declBinders" ((PVar "d")) (EBinOp "++" (EApp (EVar "localBoundNames") (EListLit (EVar "d"))) (EApp (EVar "localFunNames") (EVar "d"))))
(DTypeSig false "implMethodBinders" (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implMethodBinders" ((PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "body"))) (EApp (EVar "declBinders") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (EVar "n")) (EVar "ps")) (EVar "body")) (EVar "noDeclLoc")) (EVar "noBinderId"))))
(DTypeSig false "ifaceMethodBinders" (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodBinders" ((PCon "IfaceMethod" (PVar "n") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "ps") (PVar "body")) () (EApp (EVar "implMethodBinders") (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "ps")) (EVar "body"))))))) (EVar "clauses")))
(DFunDef false "ifaceMethodBinders" (PWild) (EListLit))
(DTypeSig false "localFunNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "localFunNames" ((PVar "d")) (EBlock (DoLet false false (PVar "acc") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EApp (EVar "mapProg") (EApp (EVar "noteLocalFuns") (EVar "acc"))) (EListLit (EVar "d")))) (DoExpr (EUnOp "!" (EVar "acc")))))
(DTypeSig false "noteLocalFuns" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "noteLocalFuns" ((PVar "acc") (PAs "e" (PCon "ELetGroup" (PVar "binds") PWild))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "acc")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds")) (EUnOp "!" (EVar "acc"))))) (DoExpr (EVar "e"))))
(DFunDef false "noteLocalFuns" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "rewritePat" (TyFun (TyCon "RecOrders") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PRec" (PVar "name") (PVar "org") (PVar "recFields") PWild)) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "Some" (PVar "labels")) () (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "recPatForLabel") (EVar "fo")) (EVar "recFields"))) (EVar "labels")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteRecPatField") (EVar "fo"))) (EVar "recFields"))) (EVar "False")))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "args"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "h"))) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "t"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "ps"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "ps"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p"))))
(DFunDef false "rewritePat" (PWild (PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild)))) (EVar "p"))
(DTypeSig false "recPatForLabel" (TyFun (TyCon "RecOrders") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyCon "String") (TyCon "Pat")))))
(DFunDef false "recPatForLabel" ((PVar "fo") (PVar "recFields") (PVar "label")) (EMatch (EApp (EApp (EVar "findRecField") (EVar "label")) (EVar "recFields")) (arm (PCon "Some" (PCon "RecPatField" PWild (PVar "fl") PWild (PCon "Some" (PVar "sub")))) () (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EMethodRef "sub"))) (arm (PCon "Some" (PCon "RecPatField" PWild (PVar "fl") (PVar "bid") (PCon "None"))) () (EApp (EApp (EApp (EVar "PVar") (EVar "label")) (EVar "fl")) (EVar "bid"))) (arm (PCon "None") () (EVar "PWild"))))
(DTypeSig false "findRecField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "Option") (TyCon "RecPatField")))))
(DFunDef false "findRecField" (PWild (PList)) (EVar "None"))
(DFunDef false "findRecField" ((PVar "label") (PCons (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PVar "sub")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "l") (EVar "label")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EMethodRef "sub"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "findRecField") (EVar "label")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "rewriteRecPatField" (TyFun (TyCon "RecOrders") (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "rewriteRecPatField" ((PVar "fo") (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PCon "Some" (PVar "sub")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EMethodRef "sub")))))
(DFunDef false "rewriteRecPatField" (PWild (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EVar "None")))
(DTypeSig false "rewriteProgramRecPats" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "rewriteProgramRecPats" ((PVar "fo0") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "fo") (EApp (EVar "recOrdersOf") (EVar "fo0"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteBindRP") (EVar "fo"))) (EVar "groups"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteImplRP") (EVar "fo"))) (EVar "implEntries"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "rewriteBindRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "rewriteBindRP" ((PVar "fo") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteClauseRP") (EVar "fo"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "rewriteClauseRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "rewriteClauseRP" ((PVar "fo") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DTypeSig false "rewriteImplRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "rewriteImplRP" ((PVar "fo") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "ps")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body")))))
(DFunDef false "rewriteImplRP" ((PVar "fo") (PCon "CImplEntry" (PVar "n") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "ifaceId") (PVar "tag") (PVar "key") (PVar "sym") (PVar "ps") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "n")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceId")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "ps")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body")))))
(DTypeSig false "rewriteExprRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "rewriteExprRP" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "rewriteExprRP" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CApp" (PVar "f") (PVar "xs") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "f"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "xs"))) (EVar "site")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e1"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e2"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteBindRP") (EVar "fo"))) (EVar "binds"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteArmRP") (EVar "fo"))) (EVar "arms"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PVar "arms2") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteArmRP") (EVar "fo"))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "scrut"))) (EVar "arms2")) (EApp (EApp (EVar "compileArmsC") (EApp (EVar "treeFailSite") (EVar "tree"))) (EVar "arms2"))))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "c"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "t"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "l"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "es"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "es"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EApp (EVar "normalizeRecordOrder") (EVar "fo")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CFieldAccess" (PVar "ex") (PVar "f") (PVar "n") PWild)) (EApp (EApp (EApp (EApp (EVar "stampFieldAccess") (EVar "fo")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "ex"))) (EVar "f")) (EVar "n")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "normalizeRecordUpdate") (EVar "fo")) (EVar "name")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "normalizeVariantUpdate") (EVar "fo")) (EVar "con")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "es"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "lo"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "lo"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteStmtRP") (EVar "fo"))) (EVar "stmts"))))
(DFunDef false "rewriteExprRP" (PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "r") (PVar "ir") (PVar "mr")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EVar "r")) (EVar "ir")) (EVar "mr"))))
(DFunDef false "rewriteExprRP" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DTypeSig false "rewriteArmRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "rewriteArmRP" ((PVar "fo") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteGuardRP") (EVar "fo"))) (EVar "guards"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteArmRP" ((PVar "fo") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteGuardRP") (EVar "fo"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "rewriteGuardRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "rewriteGuardRP" ((PVar "fo") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteGuardRP" ((PVar "fo") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DTypeSig false "rewriteStmtRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DTypeSig false "rewriteFieldRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "rewriteFieldRP" ((PVar "fo") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DData Private "RecOrders" () ((variant "RecOrders" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "recOrdersOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "RecOrders")))
(DFunDef false "recOrdersOf" ((PVar "fo")) (EBlock (DoLet false false (PVar "rev") (EApp (EVar "reverseL") (EVar "fo"))) (DoExpr (EApp (EApp (EVar "RecOrders") (EApp (EApp (EVar "omFromPairs") (EVar "rev")) (EVar "omEmpty"))) (EApp (EApp (EVar "recLabelOwners") (EVar "rev")) (EVar "omEmpty"))))))
(DTypeSig false "recLabelOwners" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recLabelOwners" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "recLabelOwners" ((PCons (PTuple (PVar "name") (PVar "labels")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "recLabelOwners") (EVar "rest")) (EApp (EApp (EApp (EVar "insertOwner") (ETuple (EVar "name") (EVar "labels"))) (EVar "labels")) (EVar "acc"))))
(DTypeSig false "insertOwner" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "insertOwner" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "insertOwner" ((PVar "owner") (PCons (PVar "l") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "insertOwner") (EVar "owner")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "l")) (EVar "owner")) (EVar "acc"))))
(DTypeSig false "recLabelsOf" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recLabelsOf" ((PCon "RecOrders" (PVar "byName") PWild) (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName")))
(DTypeSig false "recOwnerOfLabel" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recOwnerOfLabel" ((PCon "RecOrders" PWild (PVar "byLabel")) (PVar "label")) (EApp (EApp (EVar "omLookup") (EVar "label")) (EVar "byLabel")))
(DTypeSig false "resolveRecord" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "resolveRecord" ((PVar "fo") (PVar "name") (PVar "label")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "Some" (PVar "labels")) () (EIf (EApp (EApp (EVar "contains") (EVar "label")) (EVar "labels")) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "labels"))) (EApp (EApp (EVar "recOwnerOfLabel") (EVar "fo")) (EVar "label")))) (arm (PCon "None") () (EApp (EApp (EVar "recOwnerOfLabel") (EVar "fo")) (EVar "label")))))
(DTypeSig false "labelOrdinal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "labelOrdinal" ((PVar "label") (PVar "labels")) (EApp (EApp (EApp (EVar "labelOrdinalFrom") (ELit (LInt 0))) (EVar "label")) (EVar "labels")))
(DTypeSig false "labelOrdinalFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "labelOrdinalFrom" (PWild PWild (PList)) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "labelOrdinalFrom" ((PVar "i") (PVar "label") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EVar "l") (EVar "label")) (EVar "i") (EApp (EApp (EApp (EVar "labelOrdinalFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "label")) (EVar "rest"))))
(DTypeSig false "stampFieldAccess" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "CExpr"))))))
(DFunDef false "stampFieldAccess" ((PVar "fo") (PVar "ex") (PLit (LString "value")) (PVar "n")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "n")) (arm (PCon "Some" (PVar "labels")) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "value"))) (EVar "labels")))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (ELit (LString "value"))) (EVar "n")) (EApp (EApp (EVar "labelOrdinal") (ELit (LString "value"))) (EVar "labels")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (ELit (LString "value"))) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))))
(DFunDef false "stampFieldAccess" ((PVar "fo") (PVar "ex") (PVar "f") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "resolveRecord") (EVar "fo")) (EVar "n")) (EVar "f")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "labels"))) () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (EVar "f")) (EVar "name")) (EApp (EApp (EVar "labelOrdinal") (EVar "f")) (EVar "labels")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (EVar "f")) (EVar "n")) (EUnOp "-" (ELit (LInt 1)))))))
(DTypeSig false "normalizeRecordOrder" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr")))))
(DFunDef false "normalizeRecordOrder" ((PVar "fo") (PVar "name") (PVar "fields")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields"))) (arm (PCon "Some" (PVar "labels")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "map") (EVar "cFieldLabel")) (EVar "fields"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isPermutationOf") (EVar "written")) (EVar "labels"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields")) (EIf (EBinOp "==" (EVar "written") (EVar "labels")) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampField") (EVar "labels"))) (EVar "fields"))) (EApp (EApp (EVar "bindFieldTemps") (EVar "fields")) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "recTempField") (EVar "labels"))) (EVar "labels")))))))))))
(DTypeSig false "normalizeRecordUpdate" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "normalizeRecordUpdate" (PWild (PVar "name") (PVar "base") (PList)) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EListLit)))
(DFunDef false "normalizeRecordUpdate" ((PVar "fo") (PVar "name") (PVar "base") (PAs "fields" (PCons (PCon "CField" (PVar "k0") PWild PWild) PWild))) (EMatch (EApp (EApp (EApp (EVar "resolveRecord") (EVar "fo")) (EVar "name")) (EVar "k0")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EVar "fields"))) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "labels"))) () (EApp (EApp (EApp (EApp (EVar "stampUpdate") (EApp (EVar "CRecordUpdate") (EVar "rname"))) (EVar "labels")) (EVar "base")) (EVar "fields")))))
(DTypeSig false "normalizeVariantUpdate" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "normalizeVariantUpdate" ((PVar "fo") (PVar "con") (PVar "base") (PVar "fields")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "con")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base")) (EVar "fields"))) (arm (PCon "Some" (PVar "labels")) () (EApp (EApp (EApp (EApp (EVar "stampUpdate") (EApp (EVar "CVariantUpdate") (EVar "con"))) (EVar "labels")) (EVar "base")) (EVar "fields")))))
(DTypeSig false "stampUpdate" (TyFun (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "stampUpdate" ((PVar "mk") (PVar "labels") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "stamped") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampField") (EVar "labels"))) (EVar "fields"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "f")) (EBinOp "<" (EApp (EVar "cFieldOrdinal") (EVar "f")) (ELit (LInt 0))))) (EVar "stamped")) (EApp (EApp (EVar "mk") (EVar "base")) (EVar "fields")) (EIf (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "<" (EApp (EVar "cFieldOrdinal") (EVar "a")) (EApp (EVar "cFieldOrdinal") (EVar "b"))))) (EVar "stamped")) (EApp (EApp (EVar "mk") (EVar "base")) (EVar "stamped")) (EApp (EApp (EApp (EVar "bindUpdateTemps") (EVar "stamped")) (EApp (EApp (EVar "mk") (EApp (EApp (EVar "CVar") (EVar "updateBaseTemp")) (EVar "AGlobal"))) (EApp (EApp (EMethodRef "map") (EVar "recTempFieldOf")) (EApp (EVar "sortByOrdinal") (EVar "stamped"))))) (EVar "base")))))))
(DTypeSig false "sortByOrdinal" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "CField"))))
(DFunDef false "sortByOrdinal" ((PVar "fs")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "cFieldOrdinal") (EVar "a"))) (EApp (EVar "cFieldOrdinal") (EVar "b"))))) (EVar "fs")))
(DTypeSig false "isPermutationOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "isPermutationOf" ((PVar "written") (PVar "labels")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "written")) (EApp (EVar "listLen") (EVar "labels"))) (EApp (EApp (EVar "allList") (ELam ((PVar "l")) (EApp (EApp (EVar "contains") (EVar "l")) (EVar "written")))) (EVar "labels"))))
(DTypeSig false "cFieldLabel" (TyFun (TyCon "CField") (TyCon "String")))
(DFunDef false "cFieldLabel" ((PCon "CField" (PVar "k") PWild PWild)) (EVar "k"))
(DTypeSig false "cFieldOrdinal" (TyFun (TyCon "CField") (TyCon "Int")))
(DFunDef false "cFieldOrdinal" ((PCon "CField" PWild (PVar "o") PWild)) (EVar "o"))
(DTypeSig false "stampField" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "stampField" ((PVar "labels") (PCon "CField" (PVar "k") PWild (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EApp (EApp (EVar "labelOrdinal") (EVar "k")) (EVar "labels"))) (EVar "e")))
(DTypeSig false "recTempName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "recTempName" ((PVar "label")) (EBinOp "++" (ELit (LString "$rf$")) (EVar "label")))
(DTypeSig false "updateBaseTemp" (TyCon "String"))
(DFunDef false "updateBaseTemp" () (ELit (LString "$rf$base")))
(DTypeSig false "recTempField" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "CField"))))
(DFunDef false "recTempField" ((PVar "labels") (PVar "label")) (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EApp (EApp (EVar "labelOrdinal") (EVar "label")) (EVar "labels"))) (EApp (EApp (EVar "CVar") (EApp (EVar "recTempName") (EVar "label"))) (EVar "AGlobal"))))
(DTypeSig false "recTempFieldOf" (TyFun (TyCon "CField") (TyCon "CField")))
(DFunDef false "recTempFieldOf" ((PCon "CField" (PVar "k") (PVar "o") PWild)) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "CVar") (EApp (EVar "recTempName") (EVar "k"))) (EVar "AGlobal"))))
(DTypeSig false "bindFieldTemps" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "bindFieldTemps" ((PList) (PVar "body")) (EVar "body"))
(DFunDef false "bindFieldTemps" ((PCons (PCon "CField" (PVar "k") PWild (PVar "ex")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "recTempName") (EVar "k"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "ex")) (EApp (EApp (EVar "bindFieldTemps") (EVar "rest")) (EVar "body"))))
(DTypeSig false "bindUpdateTemps" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "bindUpdateTemps" ((PVar "fields") (PVar "body") (PVar "base")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "updateBaseTemp")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId"))) (EVar "base")) (EApp (EApp (EVar "bindFieldTemps") (EVar "fields")) (EVar "body"))))
(DTypeSig false "compileArmsC" (TyFun (TyCon "FailSite") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))))
(DFunDef false "compileArmsC" ((PVar "site") (PVar "arms")) (EApp (EApp (EApp (EVar "compileTree") (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "carmHasGuard")) (EVar "arms"))) (EApp (EApp (EVar "cInitialRows") (EVar "arms")) (ELit (LInt 0)))))
(DTypeSig false "carmHasGuard" (TyFun (TyCon "CArm") (TyCon "Bool")))
(DFunDef false "carmHasGuard" ((PCon "CArm" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DFunDef false "carmHasGuard" ((PCon "CArmAlt" (PVar "pat") (PVar "gs") PWild)) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "gs")) (EApp (EVar "patNeedsGuard") (EVar "pat"))))
(DTypeSig false "cInitialRows" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "cInitialRows" ((PList) PWild) (EListLit))
(DFunDef false "cInitialRows" ((PCons (PVar "arm") (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (EListLit (EApp (EVar "canonPat") (EApp (EVar "carmPat") (EVar "arm")))) (EVar "i")) (EApp (EApp (EVar "cInitialRows") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "carmPat" (TyFun (TyCon "CArm") (TyCon "Pat")))
(DFunDef false "carmPat" ((PCon "CArm" (PVar "pat") PWild PWild)) (EVar "pat"))
(DFunDef false "carmPat" ((PCon "CArmAlt" (PVar "pat") PWild PWild)) (EVar "pat"))
(DTypeSig true "lowerGroupsWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CBind")))))
(DFunDef false "lowerGroupsWith" ((PVar "facts") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldBind") (EVar "noLetCheck"))) (EApp (EApp (EVar "lowerGroupsRaw") (EVar "facts")) (EVar "prog"))))
(DTypeSig false "lowerGroupsRaw" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CBind")))))
(DFunDef false "lowerGroupsRaw" ((PVar "facts") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "groupOriginClauses") (EApp (EApp (EApp (EVar "funClausesOf") (EVar "facts")) (EApp (EApp (EVar "originsFor") (EVar "facts")) (EVar "prog"))) (EVar "prog")))))
(DTypeSig false "originsFor" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "SymbolOrigins"))))
(DFunDef false "originsFor" ((PVar "facts") (PVar "prog")) (EMatch (EFieldAccess (EVar "facts") "pfSymbolOrigins") (arm (PCon "Some" (PVar "origins")) () (EVar "origins")) (arm (PCon "None") () (EApp (EVar "singleProgramOrigins") (EVar "prog")))))
(DData Abstract "OriginClause" () ((variant "OriginClause" (ConPos (TyCon "SymbolOrigin") (TyCon "String") (TyCon "CClause") (TyCon "Loc") (TyCon "BinderId")))) ())
(DTypeSig false "groupOriginClauses" (TyFun (TyApp (TyCon "List") (TyCon "OriginClause")) (TyApp (TyCon "List") (TyTuple (TyCon "SymbolOrigin") (TyCon "CBind")))))
(DFunDef false "groupOriginClauses" ((PVar "clauses")) (EApp (EApp (EMethodRef "map") (EVar "groupToBind")) (EApp (EVar "groupSortIndex") (EApp (EVar "groupRuns") (EApp (EVar "groupSortKey") (EApp (EApp (EVar "groupTag") (EVar "clauses")) (ELit (LInt 0))))))))
(DTypeSig false "groupTag" (TyFun (TyApp (TyCon "List") (TyCon "OriginClause")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))))))
(DFunDef false "groupTag" ((PList) PWild) (EListLit))
(DFunDef false "groupTag" ((PCons (PAs "row" (PCon "OriginClause" (PVar "origin") PWild PWild PWild PWild)) (PVar "rest")) (PVar "i")) (EBinOp "::" (ETuple (ETuple (EApp (EVar "originKey") (EVar "origin")) (EVar "i")) (EVar "row")) (EApp (EApp (EVar "groupTag") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "lgSplit" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "lgSplit" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "lgSplit" ((PList (PVar "x"))) (ETuple (EListLit (EVar "x")) (EListLit)))
(DFunDef false "lgSplit" ((PCons (PVar "x") (PCons (PVar "y") (PVar "rest")))) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "lgSplit") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "x") (EVar "a")) (EBinOp "::" (EVar "y") (EVar "b"))))))
(DTypeSig false "groupSortKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause")))))
(DFunDef false "groupSortKey" ((PList)) (EListLit))
(DFunDef false "groupSortKey" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "groupSortKey" ((PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "lgSplit") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "groupMergeKey") (EApp (EVar "groupSortKey") (EVar "a"))) (EApp (EVar "groupSortKey") (EVar "b"))))))
(DTypeSig false "groupMergeKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))))))
(DFunDef false "groupMergeKey" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "groupMergeKey" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "groupMergeKey" ((PCons (PAs "x" (PTuple (PTuple (PVar "k") (PVar "i")) PWild)) (PVar "xs")) (PCons (PAs "y" (PTuple (PTuple (PVar "l") (PVar "j")) PWild)) (PVar "ys"))) (EMatch (EApp (EApp (EVar "stringCompare") (EVar "k")) (EVar "l")) (arm (PCon "Lt") () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "groupMergeKey") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys"))))) (arm (PCon "Gt") () (EBinOp "::" (EVar "y") (EApp (EApp (EVar "groupMergeKey") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))) (arm (PCon "Eq") () (EIf (EBinOp "<=" (EVar "i") (EVar "j")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "groupMergeKey") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "groupMergeKey") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))))))
(DTypeSig false "groupRuns" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause"))))))
(DFunDef false "groupRuns" ((PList)) (EListLit))
(DFunDef false "groupRuns" ((PCons (PTuple (PTuple (PVar "key") (PVar "i")) (PVar "row")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rows") (PVar "others")) (EApp (EApp (EVar "groupSpan") (EVar "key")) (EVar "rest"))) (DoExpr (EBinOp "::" (ETuple (EVar "i") (EBinOp "::" (EVar "row") (EVar "rows"))) (EApp (EVar "groupRuns") (EVar "others"))))))
(DTypeSig false "groupSpan" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause"))) (TyTuple (TyApp (TyCon "List") (TyCon "OriginClause")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "OriginClause")))))))
(DFunDef false "groupSpan" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "groupSpan" ((PVar "key") (PCons (PAs "row" (PTuple (PTuple (PVar "next") PWild) (PVar "clause"))) (PVar "rest"))) (EIf (EBinOp "==" (EVar "key") (EVar "next")) (EBlock (DoLet false false (PTuple (PVar "rows") (PVar "others")) (EApp (EApp (EVar "groupSpan") (EVar "key")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "clause") (EVar "rows")) (EVar "others")))) (ETuple (EListLit) (EBinOp "::" (EVar "row") (EVar "rest")))))
(DTypeSig false "groupSortIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause"))))))
(DFunDef false "groupSortIndex" ((PList)) (EListLit))
(DFunDef false "groupSortIndex" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "groupSortIndex" ((PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "lgSplit") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "groupMergeIndex") (EApp (EVar "groupSortIndex") (EVar "a"))) (EApp (EVar "groupSortIndex") (EVar "b"))))))
(DTypeSig false "groupMergeIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause")))))))
(DFunDef false "groupMergeIndex" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "groupMergeIndex" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "groupMergeIndex" ((PCons (PAs "x" (PTuple (PVar "i") PWild)) (PVar "xs")) (PCons (PAs "y" (PTuple (PVar "j") PWild)) (PVar "ys"))) (EIf (EBinOp "<=" (EVar "i") (EVar "j")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "groupMergeIndex") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "groupMergeIndex") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "groupToBind" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "OriginClause"))) (TyTuple (TyCon "SymbolOrigin") (TyCon "CBind"))))
(DFunDef false "groupToBind" ((PTuple PWild (PCons (PAs "first" (PCon "OriginClause" (PVar "origin") (PVar "name") PWild (PVar "site") (PVar "bid"))) (PVar "rows")))) (ETuple (EVar "origin") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "clauseOf")) (EBinOp "::" (EVar "first") (EVar "rows")))) (EVar "site")) (EVar "bid"))))
(DFunDef false "groupToBind" (PWild) (EApp (EVar "panic") (ELit (LString "symbol origin: empty clause group"))))
(DTypeSig false "clauseOf" (TyFun (TyCon "OriginClause") (TyCon "CClause")))
(DFunDef false "clauseOf" ((PCon "OriginClause" PWild PWild (PVar "clause") PWild PWild)) (EVar "clause"))
(DTypeSig true "ifaceImplHeadTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "ifaceImplHeadTable" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceImplHeadEntries")) (EVar "prog")))
(DTypeSig false "ifaceImplHeadEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "ifaceImplHeadEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceImplHeadEntries") (EVar "d")))
(DFunDef false "ifaceImplHeadEntries" ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs"))) true)) (EListLit (ETuple (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName")) (EVar "ifaceName") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs"))) (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None")))))
(DFunDef false "ifaceImplHeadEntries" (PWild) (EListLit))
(DTypeSig true "stampImplSymbols" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampImplSymbols" ((PVar "pins") (PVar "program")) (EApp (EApp (EApp (EVar "stampImplSymbolsWith") (EVar "False")) (EVar "pins")) (EVar "program")))
(DTypeSig false "stampImplSymbolsWith" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "stampImplSymbolsWith" ((PVar "byKey") (PVar "pins") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EVar "implEntryRow")) (EVar "impls"))) (DoLet false false (PVar "collide") (EIf (EVar "byKey") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "tag") PWild)) (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag")))) (EVar "rows"))) (EVar "omEmpty")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rows")) (EVar "omEmpty")) (EVar "omEmpty")))) (DoLet false false (PVar "pinned") (EApp (EApp (EVar "pinTable") (EVar "pins")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "stampEntry") (EVar "collide")) (EVar "pinned"))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "implEntryRow" (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))
(DFunDef false "implEntryRow" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplTagged" (PVar "tag") (PVar "key") PWild PWild PWild PWild PWild))) (ETuple (EVar "m") (EVar "tag") (EVar "key")))
(DFunDef false "implEntryRow" ((PCon "CImplEntry" (PVar "m") PWild PWild (PCon "CImplDefault" PWild (PVar "tag") (PVar "key") PWild PWild PWild PWild))) (ETuple (EVar "m") (EVar "tag") (EVar "key")))
(DTypeSig false "pinTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "pinTable" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "pinTable" ((PCons (PTuple (PVar "m") (PVar "key") (PVar "tag")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "pinTable") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "key"))) (EVar "tag")) (EVar "acc"))))
(DTypeSig false "stampEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))))
(DFunDef false "stampEntry" ((PVar "collide") (PVar "pinned") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") PWild (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EApp (EApp (EApp (EApp (EVar "implSymTagFor") (EVar "collide")) (EVar "pinned")) (EVar "m")) (EVar "tag")) (EVar "key"))) (ELit (LString ""))) (ELit (LString "")))) (EVar "pos")) (EVar "pats")) (EVar "body"))))
(DFunDef false "stampEntry" ((PVar "collide") (PVar "pinned") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") PWild (PVar "pos") (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EApp (EApp (EApp (EVar "ImplSym") (EApp (EApp (EApp (EApp (EApp (EVar "implSymTagFor") (EVar "collide")) (EVar "pinned")) (EVar "m")) (EVar "tag")) (EVar "key"))) (EApp (EVar "injectiveIdent") (EVar "w"))) (EApp (EVar "injectiveIdent") (EVar "key")))) (EVar "pos")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "implSymTagFor" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))))
(DFunDef false "implSymTagFor" ((PVar "collide") (PVar "pinned") (PVar "method") (PVar "tag") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "implHeadKey") (EVar "method")) (EVar "key"))) (EVar "pinned")) (arm (PCon "Some" (PVar "pinnedTag")) () (EVar "pinnedTag")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "implSymTagOf") (EVar "collide")) (EVar "method")) (EVar "tag")) (EVar "key")))))
(DTypeSig false "implSymTagOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "implSymTagOf" ((PVar "collide") (PVar "method") (PVar "tag") (PVar "key")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "implHeadKey") (EVar "method")) (EVar "tag"))) (EVar "collide")) (EApp (EVar "injectiveIdent") (EVar "key")) (EApp (EVar "injectiveIdent") (EVar "tag"))))
(DTypeSig false "collidingHeads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "collidingHeads" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "collidingHeads" ((PCons (PTuple (PVar "m") (PVar "tag") (PVar "key")) (PVar "rest")) (PVar "firstKey") (PVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (EVar "firstKey")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (EVar "key")) (EVar "firstKey"))) (EVar "acc"))) (arm (PCon "Some" (PVar "k0")) () (EIf (EBinOp "==" (EVar "k0") (EVar "key")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EVar "firstKey")) (EVar "acc")) (EApp (EApp (EApp (EVar "collidingHeads") (EVar "rest")) (EVar "firstKey")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "implHeadKey") (EVar "m")) (EVar "tag"))) (ELit LUnit)) (EVar "acc")))))))
(DTypeSig false "implHeadKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "implHeadKey" ((PVar "m") (PVar "tag")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))))
(DTypeSig true "lowerImplsWithFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))))))
(DFunDef false "lowerImplsWithFacts" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dispositions") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldImpl") (EVar "noLetCheck"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplsRaw") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "dispositions")) (ELam (PWild) (EVar "True"))) (EVar "prog"))))
(DTypeSig false "heirsOf" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "heirsOf" ((PVar "linked") (PVar "prog")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "declaredInstanceWords") (EVar "prog"))) (DoExpr (ELam ((PVar "word")) (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "own"))))) (EBlock (DoLet false false (PVar "owned") (EApp (EVar "linkedInstanceKeys") (EVar "linked"))) (DoExpr (ELam ((PVar "word")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "owned"))))))))
(DTypeSig false "declaredInstanceWords" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "declaredInstanceWords" ((PVar "prog")) (ELetGroup ((lgb "wordOf" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "wordOf") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs"))) true)) (EListLit (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None")))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "wordOf")) (EVar "prog"))) (EVar "omEmpty"))))
(DTypeSig false "lowerImplsRaw" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))
(DFunDef false "lowerImplsRaw" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dispositions") (PVar "heir") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerDeclImpl") (EVar "facts")) (EApp (EVar "positionsIndex") (EVar "disp"))) (EVar "reqCounts")) (EVar "arities")) (EVar "dispositions")) (EVar "heir"))) (EVar "prog")))
(DTypeSig false "linkedInstanceKeys" (TyFun (TyCon "LinkedRows") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "linkedInstanceKeys" ((PVar "linked")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "LinkedInstance")) (EFieldAccess (EVar "i") "liKey")))) (EFieldAccess (EVar "linked") "linkedInstances"))) (EVar "omEmpty")))
(DData Private "PositionsIndex" () ((variant "PositionsIndex" (ConNamed (field "pxIdentity" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))) (field "pxSpelling" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))))))) ())
(DTypeSig false "positionsIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyCon "PositionsIndex")))
(DFunDef false "positionsIndex" ((PVar "rows")) (EApp (EApp (EVar "positionsIndexGo") (EVar "rows")) (EApp (EApp (EVar "PositionsIndex") (EVar "omEmpty")) (EVar "omEmpty"))))
(DTypeSig false "positionsIndexGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "PositionsIndex") (TyCon "PositionsIndex"))))
(DFunDef false "positionsIndexGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "positionsIndexGo" ((PCons (PTuple (PTuple (PVar "ident") (PVar "iface") (PVar "m")) (PVar "p")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "positionsIndexGo") (EVar "rest")) (EApp (EApp (EVar "PositionsIndex") (EIf (EBinOp "==" (EVar "ident") (ELit (LString ""))) (EFieldAccess (EVar "acc") "pxIdentity") (EApp (EApp (EApp (EVar "insertFirst") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ident"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EVar "p")) (EFieldAccess (EVar "acc") "pxIdentity")))) (EApp (EApp (EApp (EVar "insertFirst") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EVar "p")) (EFieldAccess (EVar "acc") "pxSpelling")))))
(DTypeSig false "insertFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "insertFirst" ((PVar "k") (PVar "p") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m")) (arm (PCon "Some" PWild) () (EVar "m")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "p")) (EVar "m")))))
(DTypeSig false "positionsOf" (TyFun (TyCon "PositionsIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "positionsOf" ((PVar "ix") (PVar "ident") (PVar "iface") (PVar "m")) (EMatch (EIf (EBinOp "==" (EVar "ident") (ELit (LString ""))) (EVar "None") (EApp (EApp (EVar "omLookup") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ident"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EFieldAccess (EVar "ix") "pxIdentity"))) (arm (PCon "Some" (PVar "p")) () (EVar "p")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EListLit (ELit (LInt 0)))) (EApp (EApp (EVar "omLookup") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EFieldAccess (EVar "ix") "pxSpelling"))))))
(DTypeSig false "lowerDeclImpl" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "PositionsIndex") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))
(DFunDef false "lowerDeclImpl" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dt") (PVar "heir") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs")) (rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerImplMethod") (EVar "facts")) (EVar "disp")) (EVar "arities")) (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs"))) (EVar "methods"))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EMatch (EVar "dt") (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerInheritedDefault") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "t")) (EVar "heir")) (EVar "o")) (EVar "ifaceName"))) (EVar "methods"))) (arm (PCon "None") () (EListLit)))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "lowerImplMethod" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "PositionsIndex") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))
(DFunDef false "lowerImplMethod" ((PVar "facts") (PVar "disp") (PVar "arities") (PVar "o") (PVar "ifaceName") (PVar "typeArgs") (PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs")))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None"))) (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "positionsOf") (EVar "disp")) (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "clause")) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "mname")) (EApp (EVar "tyvarsInArgs") (EVar "typeArgs"))) (EApp (EApp (EApp (EApp (EVar "declaredArityOr") (EVar "arities")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "mname")) (EApp (EVar "fst") (EVar "clause")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "noImplSym")) (EVar "positions")) (EApp (EVar "fst") (EVar "clause"))) (EApp (EVar "snd") (EVar "clause")))))) (EApp (EApp (EApp (EVar "lowerOrClause") (EVar "facts")) (EVar "pats")) (EVar "body"))))))
(DTypeSig false "lowerInheritedDefault" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "PositionsIndex") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "DispositionTable") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))))
(DFunDef false "lowerInheritedDefault" (PWild PWild PWild PWild PWild PWild PWild PWild (PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
(DFunDef false "lowerInheritedDefault" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dt") (PVar "heir") (PVar "o") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerDefaultClause") (EVar "facts")) (EVar "disp")) (EVar "reqCounts")) (EVar "arities")) (EVar "dt")) (EVar "heir")) (EVar "o")) (EVar "ifaceName")) (EVar "mname")) (EVar "pats")) (EVar "body")))))) (EVar "clauses")))
(DTypeSig false "lowerDefaultClause" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "PositionsIndex") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "DispositionTable") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))))))
(DFunDef false "lowerDefaultClause" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dt") (PVar "heir") (PVar "o") (PVar "ifaceName") (PVar "mname") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "ifaceWord") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (DoLet false false (PVar "heirs") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "shape")) (EApp (EVar "heir") (EFieldAccess (EVar "shape") "isWord")))) (EApp (EApp (EApp (EVar "inheritorsOf") (EVar "ifaceWord")) (EVar "mname")) (EVar "dt")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "heirs")) (EListLit) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "positionsOf") (EVar "disp")) (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname"))) (DoLet false false (PVar "nMethodDicts") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoLet false false (PVar "receiver") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$dict_")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nMethodDicts")))) (ELit (LString "")))) (DoLet false false (PVar "clauses") (EApp (EApp (EApp (EVar "lowerErasedClause") (EVar "facts")) (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EBinOp "++" (EApp (EApp (EVar "drop") (EVar "nMethodDicts")) (EVar "pats")) (EApp (EVar "lamParams") (EVar "body"))))) (EApp (EVar "underLam") (EVar "body")))) (DoLet false false (PVar "spec") (ELam ((PVar "shape")) (ERecordCreate "DefaultRow" ((fa "drSelf" (EApp (EVar "defaultReceiverDict") (EVar "mname"))) (fa "drReceiver" (EVar "receiver")) (fa "drIface" (EVar "ifaceWord")) (fa "drWord" (EFieldAccess (EVar "shape") "isWord")) (fa "drSupers" (EApp (EApp (EApp (EVar "receiverFields") (EVar "receiver")) (ELit (LInt 0))) (EApp (EApp (EVar "ifaceSuperCount") (EVar "ifaceWord")) (EVar "dt")))) (fa "drReqs" (EApp (EApp (EApp (EVar "receiverFields") (EVar "receiver")) (EApp (EApp (EVar "ifaceSuperCount") (EVar "ifaceWord")) (EVar "dt"))) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "shape") "isWord")) (EVar "reqCounts"))))))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "clause")) (EBlock (DoLet false false (PVar "params") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "take") (EVar "nMethodDicts")) (EVar "pats")) (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "receiver")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))) (EApp (EVar "fst") (EVar "clause")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "shape")) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "mname")) (EApp (EVar "tyvarsInArgs") (EFieldAccess (EVar "shape") "isTys"))) (EApp (EApp (EApp (EApp (EVar "declaredArityOr") (EVar "arities")) (EVar "ifaceWord")) (EVar "mname")) (EVar "params"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceWord")) (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EFieldAccess (EVar "shape") "isTys")))) (EFieldAccess (EVar "shape") "isWord")) (EVar "noImplSym")) (EVar "positions")) (EVar "params")) (EApp (EApp (EVar "specializeRow") (EApp (EVar "spec") (EVar "shape"))) (EApp (EVar "snd") (EVar "clause"))))))) (EVar "heirs")))))) (EVar "clauses"))))))))
(DTypeSig false "orDefaultParams" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "orDefaultParams" ((PVar "facts") (PVar "rawPats") (PVar "body")) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "rawPats"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "patHasOr")) (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "orTested") (EVar "facts")) (EVar "pats")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))) (EListLit)) (ETuple (EVar "pats") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body")))))))
(DTypeSig false "orTested" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))))
(DFunDef false "orTested" ((PVar "facts") (PVar "pats") (PVar "body") (PVar "tail")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "scrut") (PVar "pat")) (EApp (EVar "orParams") (EVar "pats"))) (DoExpr (ETuple (EVar "params") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "orDecision") (EVar "facts")) (EApp (EVar "NoArm") (EVar "noDeclLoc"))) (EVar "scrut")) (EVar "pat")) (EVar "body")) (EVar "tail"))))))
(DData Private "DefaultRow" () ((variant "DefaultRow" (ConNamed (field "drSelf" (TyCon "String")) (field "drReceiver" (TyCon "String")) (field "drIface" (TyCon "String")) (field "drWord" (TyCon "String")) (field "drSupers" (TyApp (TyCon "List") (TyCon "Route"))) (field "drReqs" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DTypeSig false "receiverFields" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Route"))))))
(DFunDef false "receiverFields" ((PVar "recv") (PVar "from") (PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "RProj") (EApp (EVar "RDict") (EVar "recv"))) (EListLit (EVar "i"))))) (EApp (EApp (EVar "range") (EVar "from")) (EBinOp "+" (EVar "from") (EVar "n")))))
(DTypeSig false "specializeRow" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "iface") (EFieldAccess (EVar "row") "drIface")) (EApp (EApp (EVar "isReceiverRoute") (EVar "row")) (EVar "route"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EApp (EApp (EApp (EVar "RKey") (EFieldAccess (EVar "row") "drWord")) (EListLit)) (EFieldAccess (EVar "row") "drSupers"))) (EFieldAccess (EVar "row") "drReqs")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "methRoutes")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EApp (EApp (EVar "renameReceiver") (EVar "row")) (EVar "route"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "implRoutes"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "methRoutes"))))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "routes"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CVar" (PVar "x") (PVar "addr"))) (EIf (EBinOp "==" (EVar "x") (EFieldAccess (EVar "row") "drSelf")) (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "row") "drReceiver")) (EVar "addr")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr"))))
(DFunDef false "specializeRow" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CApp" (PVar "f") (PVar "xs") (PVar "site"))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "f"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "xs"))) (EVar "site")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "body"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e1"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e2"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeBind") (EVar "row"))) (EVar "binds"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "body"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeArm") (EVar "row"))) (EVar "arms"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeArm") (EVar "row"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "c"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "t"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "l"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "r"))) (EVar "tag")) (EVar "site")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "es"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "es"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeField") (EVar "row"))) (EVar "fields"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CFieldAccess" (PVar "ex") (PVar "f") (PVar "n") (PVar "o"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "ex"))) (EVar "f")) (EVar "n")) (EVar "o")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeField") (EVar "row"))) (EVar "fields"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeField") (EVar "row"))) (EVar "fields"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "es"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeList") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "lo"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "CRangeArray") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "lo"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeStmt") (EVar "row"))) (EVar "stmts"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DTypeSig false "specializeBind" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "specializeBind" ((PVar "row") (PCon "CBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeClause") (EVar "row"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "specializeClause" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "specializeClause" ((PVar "row") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "body"))))
(DTypeSig false "specializeArm" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "specializeArm" ((PVar "row") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeGuard") (EVar "row"))) (EVar "guards"))) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "body"))))
(DFunDef false "specializeArm" ((PVar "row") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EApp (EApp (EMethodRef "map") (EApp (EVar "specializeGuard") (EVar "row"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "specializeGuard" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "specializeGuard" ((PVar "row") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DFunDef false "specializeGuard" ((PVar "row") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EVar "p")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DTypeSig false "specializeStmt" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "specializeStmt" ((PVar "row") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DFunDef false "specializeStmt" ((PVar "row") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EVar "pat")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DFunDef false "specializeStmt" ((PVar "row") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DTypeSig false "specializeField" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "specializeField" ((PVar "row") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "specializeRow") (EVar "row")) (EVar "e"))))
(DTypeSig false "isReceiverRoute" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "Route") (TyCon "Bool"))))
(DFunDef false "isReceiverRoute" ((PVar "row") (PCon "RDict" (PVar "d"))) (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")))
(DFunDef false "isReceiverRoute" ((PVar "row") (PCon "RDictFwd" (PVar "d"))) (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")))
(DFunDef false "isReceiverRoute" (PWild PWild) (EVar "False"))
(DTypeSig false "renameReceiver" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "renameReceiver" ((PVar "row") (PCon "RDict" (PVar "d"))) (EApp (EVar "RDict") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")) (EFieldAccess (EVar "row") "drReceiver") (EVar "d"))))
(DFunDef false "renameReceiver" ((PVar "row") (PCon "RDictFwd" (PVar "d"))) (EApp (EVar "RDictFwd") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")) (EFieldAccess (EVar "row") "drReceiver") (EVar "d"))))
(DFunDef false "renameReceiver" ((PVar "row") (PCon "RKey" (PVar "k") (PVar "reqs") (PVar "sups"))) (EApp (EApp (EApp (EVar "RKey") (EVar "k")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "reqs"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "sups"))))
(DFunDef false "renameReceiver" ((PVar "row") (PCon "RProj" (PVar "r") (PVar "path"))) (EApp (EApp (EVar "RProj") (EApp (EApp (EVar "renameReceiver") (EVar "row")) (EVar "r"))) (EVar "path")))
(DFunDef false "renameReceiver" (PWild (PCon "RNone")) (EVar "RNone"))
(DFunDef false "renameReceiver" (PWild (PCon "RScalar" (PVar "t"))) (EApp (EVar "RScalar") (EVar "t")))
(DTypeSig true "instanceReqCounts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "instanceReqCounts" ((PVar "decls")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "decls")) (EVar "omEmpty")))
(DTypeSig false "instanceReqCountsGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "instanceReqCountsGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "instanceReqCountsGo" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "instanceReqCountsGo" ((PCons (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "implOrigin" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "implOrigin")) (EVar "iface")) (EVar "tys")) (EVar "None"))) (EApp (EVar "listLen") (EVar "reqs"))) (EVar "acc"))))
(DFunDef false "instanceReqCountsGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "instanceReqCountsGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "lamParams" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "lamParams" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "lamParams") (EVar "e")))
(DFunDef false "lamParams" ((PCon "ELam" (PVar "ps") PWild)) (EVar "ps"))
(DFunDef false "lamParams" (PWild) (EListLit))
(DTypeSig false "underLam" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "underLam" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "underLam") (EVar "e")))
(DFunDef false "underLam" ((PCon "ELam" PWild (PVar "b"))) (EVar "b"))
(DFunDef false "underLam" ((PVar "e")) (EVar "e"))
(DTypeSig true "declaredMethodArities" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))
(DFunDef false "declaredMethodArities" ((PVar "prog")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "declaredArityRow")) (EApp (EVar "methodIfaceTable") (EVar "prog")))) (EVar "omEmpty")))
(DTypeSig false "declaredArityRow" (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))) (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "declaredArityRow" ((PTuple (PVar "mname") (PTuple PWild (PVar "ifaceWord") (PVar "arity")))) (ETuple (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname")) (EVar "arity")))
(DTypeSig false "declaredArityOr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int"))))))
(DFunDef false "declaredArityOr" ((PVar "arities") (PVar "ifaceWord") (PVar "mname") (PVar "pats")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname"))) (EVar "arities")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EBinOp "-" (EApp (EVar "listLen") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))))
(DTypeSig false "methodResultFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MethodResultFact"))))
(DFunDef false "methodResultFacts" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodResultFacts")) (EVar "prog")))
(DTypeSig false "ifaceMethodResultFacts" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "MethodResultFact"))))
(DFunDef false "ifaceMethodResultFacts" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodResultFacts") (EVar "d")))
(DFunDef false "ifaceMethodResultFacts" ((PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" None) (rf "typarams" None) (rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "methodResultFact") (EApp (EApp (EVar "ifaceWordOf") (EVar "ifaceOrigin")) (EVar "name"))) (EVar "typarams"))) (EVar "methods")))
(DFunDef false "ifaceMethodResultFacts" (PWild) (EListLit))
(DTypeSig false "methodResultFact" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyCon "MethodResultFact")))))
(DFunDef false "methodResultFact" ((PVar "iface") (PVar "params") (PCon "IfaceMethod" (PVar "method") (PVar "ty") PWild PWild)) (ERecordCreate "MethodResultFact" ((fa "iface" (EVar "iface")) (fa "method" (EVar "method")) (fa "returnsHead" (EApp (EApp (EVar "tyMentionsParams") (EApp (EVar "methodResultTy") (EVar "ty"))) (EApp (EVar "headParamOnly") (EVar "params")))) (fa "callbackPositions" (EApp (EApp (EApp (EVar "selfFnPositions") (ELit (LInt 0))) (EApp (EVar "methodArgTys") (EVar "ty"))) (EVar "params"))) (fa "valueArity" (EApp (EVar "listLen") (EApp (EVar "methodArgTys") (EVar "ty")))))))
(DTypeSig false "headParamOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "headParamOnly" ((PList)) (EListLit))
(DFunDef false "headParamOnly" ((PCons (PVar "p") PWild)) (EListLit (EVar "p")))
(DTypeSig false "methodResultTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "methodResultTy" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "methodResultTy") (EVar "b")))
(DFunDef false "methodResultTy" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "methodResultTy") (EVar "t")))
(DFunDef false "methodResultTy" ((PVar "t")) (EVar "t"))
(DTypeSig false "tyMentionsParams" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tyMentionsParams" ((PCon "TyVar" (PVar "n")) (PVar "params")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PRec "TyCon" ((rf "tyConName" PWild)) false) PWild) (EVar "False"))
(DFunDef false "tyMentionsParams" ((PCon "TyApp" (PVar "a") (PVar "b")) (PVar "params")) (EBinOp "||" (EApp (EApp (EVar "tyMentionsParams") (EVar "a")) (EVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "b")) (EVar "params"))))
(DFunDef false "tyMentionsParams" ((PCon "TyFun" (PVar "a") (PVar "b")) (PVar "params")) (EBinOp "||" (EApp (EApp (EVar "tyMentionsParams") (EVar "a")) (EVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "b")) (EVar "params"))))
(DFunDef false "tyMentionsParams" ((PCon "TyTuple" (PVar "ts")) (PVar "params")) (EApp (EApp (EVar "anyList") (ELam ((PVar "t")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))) (EVar "ts")))
(DFunDef false "tyMentionsParams" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyRow" PWild (PVar "tail") PWild) (PVar "params")) (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EApp (EVar "contains") (EVar "v")) (EVar "params")))) (EVar "tail")))
(DFunDef false "tyMentionsParams" ((PCon "TyAuth" PWild PWild) PWild) (EVar "False"))
(DFunDef false "tyMentionsParams" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyNamed" PWild (PVar "t") PWild) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DFunDef false "tyMentionsParams" ((PCon "TyQual" (PVar "t") PWild PWild) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EVar "t")) (EVar "params")))
(DTypeSig false "methodArgTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "methodArgTys" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodArgTys") (EVar "t")))
(DFunDef false "methodArgTys" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodArgTys") (EVar "t")))
(DFunDef false "methodArgTys" ((PCon "TyFun" (PCon "TyNamed" PWild (PVar "a") PWild) (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgTys") (EVar "b"))))
(DFunDef false "methodArgTys" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgTys") (EVar "b"))))
(DFunDef false "methodArgTys" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "methodIfaceTable" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))))))
(DFunDef false "methodIfaceTable" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodArityEntries")) (EVar "prog")))
(DTypeSig false "ifaceMethodArityEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int"))))))
(DFunDef false "ifaceMethodArityEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodArityEntries") (EVar "d")))
(DFunDef false "ifaceMethodArityEntries" ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "ifaceMethodArityEntry") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "m")))) (EVar "methods")))
(DFunDef false "ifaceMethodArityEntries" (PWild) (EListLit))
(DTypeSig false "ifaceMethodArityEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int")))))))
(DFunDef false "ifaceMethodArityEntry" ((PVar "ifaceWord") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (ETuple (EVar "mname") (ETuple (EVar "ifaceName") (EVar "ifaceWord") (EApp (EVar "listLen") (EApp (EVar "methodArgTys") (EVar "mty"))))))
(DTypeSig false "methodContextSlotCounts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "methodContextSlotCounts" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "methodContextRows")) (EVar "prog")))
(DTypeSig false "methodContextRows" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "methodContextRows" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "methodContextRows") (EVar "d")))
(DFunDef false "methodContextRows" ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "methodContextRow") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "m")))) (EVar "methods")))
(DFunDef false "methodContextRows" (PWild) (EListLit))
(DTypeSig false "methodContextRow" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "methodContextRow" ((PVar "ifaceWord") (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild)) (EMatch (EApp (EVar "listLen") (EApp (EVar "methodLevelConstraints") (EVar "mty"))) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (EApp (EApp (EVar "ifaceMethodArityKey") (EVar "ifaceWord")) (EVar "mname")) (EVar "n"))))))
(DTypeSig true "ctorFieldTypeNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorFieldTypeNames" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "ctorFieldTypeEntries")) (EVar "prog")))
(DTypeSig false "ctorFieldTypeEntries" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorFieldTypeEntries" ((PRec "DData" ((rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EMethodRef "map") (EVar "variantFieldTypeEntry")) (EVar "variants")))
(DFunDef false "ctorFieldTypeEntries" ((PRec "DNewtype" ((rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fieldTy"))) false)) (EListLit (ETuple (EVar "con") (EListLit (EApp (EVar "tyHeadName") (EVar "fieldTy"))))))
(DFunDef false "ctorFieldTypeEntries" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ctorFieldTypeEntries") (EVar "d")))
(DFunDef false "ctorFieldTypeEntries" (PWild) (EListLit))
(DTypeSig false "variantFieldTypeEntry" (TyFun (TyCon "Variant") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "variantFieldTypeEntry" ((PCon "Variant" (PVar "name") (PCon "ConPos" (PVar "tys")))) (ETuple (EVar "name") (EApp (EApp (EMethodRef "map") (EVar "tyHeadName")) (EVar "tys"))))
(DFunDef false "variantFieldTypeEntry" ((PCon "Variant" (PVar "name") (PCon "ConNamed" (PVar "fields") PWild))) (ETuple (EVar "name") (EApp (EApp (EMethodRef "map") (EVar "fieldTyHeadName")) (EVar "fields"))))
(DTypeSig false "fieldTyHeadName" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldTyHeadName" ((PCon "Field" PWild (PVar "ty"))) (EApp (EVar "tyHeadName") (EVar "ty")))
(DTypeSig false "tyHeadName" (TyFun (TyCon "Ty") (TyCon "String")))
(DFunDef false "tyHeadName" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EVar "n"))
(DFunDef false "tyHeadName" ((PCon "TyVar" (PVar "n"))) (EVar "n"))
(DFunDef false "tyHeadName" ((PCon "TyApp" (PVar "a") PWild)) (EApp (EVar "tyHeadName") (EVar "a")))
(DFunDef false "tyHeadName" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "tyHeadName" (PWild) (ELit (LString "")))
(DTypeSig true "stampDeclaredSignatures" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "stampDeclaredSignatures" ((PVar "decls") (PAs "prog" (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "sigs") (EApp (EVar "declaredScalarSigs") (EVar "decls"))) (DoLet false false (PVar "edits") (EApp (EVar "BM.fromList") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "bindSigEdits") (EVar "sigs"))) (EVar "groups")))) (DoExpr (EApp (EApp (EVar "withBinderRows") (EApp (EApp (EMethodRef "map") (EApp (EVar "applyRowEdit") (EVar "edits"))) (EFieldAccess (EVar "facts") "factBinders"))) (EVar "prog")))))
(DData Private "RowEdit" () ((variant "RowEdit" (ConPos (TyApp (TyCon "Option") (TyCon "RuntimeType")) (TyApp (TyCon "Option") (TyCon "RuntimeType"))))) ())
(DTypeSig false "declaredScalarSigs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyApp (TyCon "Option") (TyCon "RuntimeType"))))))
(DFunDef false "declaredScalarSigs" ((PVar "decls")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EDictApp "flatMap") (EVar "declaredScalarSig")) (EVar "decls")))) (EVar "omEmpty")))
(DTypeSig false "declaredScalarSig" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyApp (TyCon "Option") (TyCon "RuntimeType")))))))
(DFunDef false "declaredScalarSig" ((PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild)) (EListLit (ETuple (EVar "name") (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EVar "scalarHeadType") (EApp (EVar "tyHeadName") (EVar "t"))))) (EApp (EVar "methodArgTys") (EVar "ty"))) (EApp (EVar "scalarHeadType") (EApp (EVar "tyHeadName") (EApp (EVar "methodRetTy") (EVar "ty"))))))))
(DFunDef false "declaredScalarSig" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "declaredScalarSig") (EVar "inner")))
(DFunDef false "declaredScalarSig" (PWild) (EListLit))
(DTypeSig false "scalarHeadType" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RuntimeType"))))
(DFunDef false "scalarHeadType" ((PLit (LString "Int"))) (EApp (EVar "Some") (EVar "RTInt")))
(DFunDef false "scalarHeadType" ((PLit (LString "Float"))) (EApp (EVar "Some") (EVar "RTFloat")))
(DFunDef false "scalarHeadType" ((PLit (LString "Bool"))) (EApp (EVar "Some") (EVar "RTBool")))
(DFunDef false "scalarHeadType" ((PLit (LString "Char"))) (EApp (EVar "Some") (EVar "RTChar")))
(DFunDef false "scalarHeadType" ((PLit (LString "String"))) (EApp (EVar "Some") (EVar "RTString")))
(DFunDef false "scalarHeadType" ((PLit (LString "Unit"))) (EApp (EVar "Some") (EVar "RTUnit")))
(DFunDef false "scalarHeadType" ((PLit (LString "U64"))) (EApp (EVar "Some") (EVar "RTU64")))
(DFunDef false "scalarHeadType" ((PLit (LString "I64"))) (EApp (EVar "Some") (EVar "RTI64")))
(DFunDef false "scalarHeadType" ((PLit (LString "U32"))) (EApp (EVar "Some") (EVar "RTU32")))
(DFunDef false "scalarHeadType" ((PLit (LString "I32"))) (EApp (EVar "Some") (EVar "RTI32")))
(DFunDef false "scalarHeadType" ((PLit (LString "U16"))) (EApp (EVar "Some") (EVar "RTU16")))
(DFunDef false "scalarHeadType" ((PLit (LString "U8"))) (EApp (EVar "Some") (EVar "RTU8")))
(DFunDef false "scalarHeadType" (PWild) (EVar "None"))
(DTypeSig false "bindSigEdits" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyApp (TyCon "Option") (TyCon "RuntimeType")))) (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "RowEdit"))))))
(DFunDef false "bindSigEdits" ((PVar "sigs") (PCon "CBind" (PVar "name") (PVar "clauses") PWild (PVar "bid"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "sigs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "ptys") (PVar "ret"))) () (EIf (EApp (EApp (EVar "allList") (EApp (EVar "clauseTakes") (EApp (EVar "listLen") (EVar "ptys")))) (EVar "clauses")) (EBinOp "::" (ETuple (EApp (EVar "binderOrdinal") (EVar "bid")) (EApp (EApp (EVar "functionSigEdit") (EVar "ptys")) (EVar "ret"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "clauseParamEdits") (EVar "ptys"))) (EVar "clauses"))) (EListLit)))))
(DTypeSig false "clauseTakes" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "clauseTakes" ((PVar "n") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "==" (EApp (EVar "listLen") (EVar "pats")) (EVar "n")))
(DTypeSig false "functionSigEdit" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyFun (TyApp (TyCon "Option") (TyCon "RuntimeType")) (TyCon "RowEdit"))))
(DFunDef false "functionSigEdit" ((PList) (PVar "ret")) (EApp (EApp (EVar "RowEdit") (EVar "ret")) (EVar "ret")))
(DFunDef false "functionSigEdit" (PWild (PVar "ret")) (EApp (EApp (EVar "RowEdit") (EVar "None")) (EVar "ret")))
(DTypeSig false "clauseParamEdits" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyFun (TyCon "CClause") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "RowEdit"))))))
(DFunDef false "clauseParamEdits" ((PVar "ptys") (PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "paramSigEdits") (EVar "ptys")) (EVar "pats")))
(DTypeSig false "paramSigEdits" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "RowEdit"))))))
(DFunDef false "paramSigEdits" ((PCons (PCon "Some" (PVar "t")) (PVar "tys")) (PCons (PCon "PVar" PWild PWild (PVar "bid")) (PVar "pats"))) (EBinOp "::" (ETuple (EApp (EVar "binderOrdinal") (EVar "bid")) (EApp (EApp (EVar "RowEdit") (EApp (EVar "Some") (EVar "t"))) (EVar "None"))) (EApp (EApp (EVar "paramSigEdits") (EVar "tys")) (EVar "pats"))))
(DFunDef false "paramSigEdits" ((PCons PWild (PVar "tys")) (PCons PWild (PVar "pats"))) (EApp (EApp (EVar "paramSigEdits") (EVar "tys")) (EVar "pats")))
(DFunDef false "paramSigEdits" (PWild PWild) (EListLit))
(DTypeSig false "applyRowEdit" (TyFun (TyApp (TyApp (TyCon "BM.Map") (TyCon "Int")) (TyCon "RowEdit")) (TyFun (TyCon "BinderRow") (TyCon "BinderRow"))))
(DFunDef false "applyRowEdit" ((PVar "edits") (PVar "row")) (EMatch (EApp (EApp (EVar "BM.get") (EApp (EVar "binderOrdinal") (EFieldAccess (EVar "row") "brId"))) (EVar "edits")) (arm (PCon "Some" (PCon "RowEdit" (PVar "ty") (PVar "ret"))) () (ERecordCreate "BinderRow" ((fa "brId" (EFieldAccess (EVar "row") "brId")) (fa "brName" (EFieldAccess (EVar "row") "brName")) (fa "brType" (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "row") "brType")) (EVar "ty"))) (fa "brReturns" (EMatch (EVar "ret") (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Some") (EVar "t"))) (arm (PCon "None") () (EFieldAccess (EVar "row") "brReturns")))) (fa "brSigned" (EFieldAccess (EVar "row") "brSigned"))))) (arm (PCon "None") () (EVar "row"))))
(DTypeSig true "validateFfiExternTypeNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "validateFfiExternTypeNames" ((PVar "rows")) (EBlock (DoExpr (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EVar "omEmpty")) (EApp (EApp (EVar "hostRows") (ELit (LString "c"))) (EVar "rows")))) (DoExpr (EVar "rows"))))
(DTypeSig false "ffiCheckExternRowsDistinct" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))) (TyCon "Unit"))))
(DFunDef false "ffiCheckExternRowsDistinct" (PWild (PList)) (ELit LUnit))
(DFunDef false "ffiCheckExternRowsDistinct" ((PVar "seen") (PCons (PTuple (PVar "n") (PTuple (PVar "sym") (PVar "sh"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "ffiRowShapeKey") (EVar "sh"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "sym")) (EVar "seen")) (arm (PCon "None") () (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ETuple (EVar "n") (EVar "k"))) (EVar "seen"))) (EVar "rest"))) (arm (PCon "Some" (PTuple PWild (PVar "prev"))) ((GBool (EBinOp "==" (EVar "prev") (EVar "k")))) (EApp (EApp (EVar "ffiCheckExternRowsDistinct") (EVar "seen")) (EVar "rest"))) (arm (PCon "Some" (PTuple (PVar "prevName") (PVar "prev"))) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign declaration collision: the C symbol `")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "` is declared twice with different signatures.\ncolliding symbol: "))) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString "\nMedaka names: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "externNamesApart") (EVar "sym")) (EVar "prevName")) (EVar "n")))) (ELit (LString "\ndeclaration 1: "))) (EApp (EVar "$core.display") (EVar "prev"))) (ELit (LString "\ndeclaration 2: "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "\nTwo foreign declarations bind ONE C symbol (by name or by a `bind c` clause), so they name ONE C function and only one of these two signatures can describe it. The other declaration's calls would be marshalled through the wrong signature -- a wrong value at exit 0, or a memory fault. Give the two declarations the same signature, or bind the differing one to a differently-named C symbol.")))))))))
(DTypeSig false "ffiRowShapeKey" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")) (TyCon "String")))
(DFunDef false "ffiRowShapeKey" ((PTuple (PVar "args") (PVar "ret"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ","))) (EVar "args")))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "ret"))) (ELit (LString ""))))
(DTypeSig false "methodRetTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "methodRetTy" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodRetTy") (EVar "t")))
(DFunDef false "methodRetTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodRetTy") (EVar "t")))
(DFunDef false "methodRetTy" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "methodRetTy") (EVar "b")))
(DFunDef false "methodRetTy" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "methodRetTy") (EVar "t")))
(DFunDef false "methodRetTy" ((PVar "t")) (EVar "t"))
(DTypeSig false "selfFnPositions" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "selfFnPositions" (PWild (PList) PWild) (EListLit))
(DFunDef false "selfFnPositions" ((PVar "i") (PCons (PVar "t") (PVar "ts")) (PVar "params")) (EIf (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "selfFnPositions") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "ts")) (EVar "params"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "selfFnPositions") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "ts")) (EVar "params")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tyIsFunReturningSelf" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyFun" PWild (PVar "b")) (PVar "params")) (EApp (EApp (EVar "tyMentionsParams") (EApp (EVar "methodResultTy") (EVar "b"))) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "params")) (EApp (EApp (EVar "tyIsFunReturningSelf") (EVar "t")) (EVar "params")))
(DFunDef false "tyIsFunReturningSelf" (PWild PWild) (EVar "False"))
(DTypeSig false "funClausesOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "SymbolOrigins") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "OriginClause"))))))
(DFunDef false "funClausesOf" ((PVar "facts") (PVar "origins") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "originClauses") (EVar "facts")) (EVar "origins")) (EVar "n")) (EVar "site")) (EVar "bid")) (EApp (EApp (EVar "FunClause") (EVar "pats")) (EVar "body"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "letGroupClausesOf") (EVar "facts")) (EVar "origins")) (EVar "binds")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "d") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "letGroupClausesOf" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "SymbolOrigins") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "OriginClause"))))))
(DFunDef false "letGroupClausesOf" ((PVar "facts") (PVar "origins") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EApp (EVar "originClauses") (EVar "facts")) (EVar "origins")) (EVar "n")) (EVar "site")) (EVar "bid"))) (EVar "clauses")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "originClauses" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "BinderId") (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "OriginClause")))))))))
(DFunDef false "originClauses" ((PVar "facts") (PVar "origins") (PVar "n") (PVar "site") (PVar "bid") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EVar "functionOrigin") (EVar "origins")) (EVar "bid")) (EVar "n"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "OriginClause") (EVar "origin")) (EVar "n")) (EVar "c")) (EVar "site")) (EVar "bid")))) (EApp (EApp (EApp (EVar "lowerClauses") (EVar "facts")) (EVar "pats")) (EVar "body"))))))
(DTypeSig false "ctorArities" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "ctorArities" ((PList)) (EListLit))
(DFunDef false "ctorArities" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "variants"))) false) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "variantArity")) (EVar "variants")) (EApp (EVar "ctorArities") (EVar "rest"))))
(DFunDef false "ctorArities" ((PCons (PRec "DNewtype" ((rf "newtypeCtor" (PVar "con"))) false) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "con") (ELit (LInt 1))) (EApp (EVar "ctorArities") (EVar "rest"))))
(DFunDef false "ctorArities" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "ctorArities") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "ctorArities" ((PCons PWild (PVar "rest"))) (EApp (EVar "ctorArities") (EVar "rest")))
(DTypeSig false "nodeTag" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "nodeTag" ((PCon "ESection" PWild)) (ELit (LString "ESection")))
(DFunDef false "nodeTag" ((PCon "EGuards" PWild)) (ELit (LString "EGuards")))
(DFunDef false "nodeTag" ((PCon "EDo" PWild PWild)) (ELit (LString "EDo")))
(DFunDef false "nodeTag" ((PCon "EStringInterp" PWild)) (ELit (LString "EStringInterp")))
(DFunDef false "nodeTag" ((PCon "EVariantUpdate" PWild PWild PWild PWild)) (ELit (LString "EVariantUpdate")))
(DFunDef false "nodeTag" ((PCon "EMapLit" PWild PWild)) (ELit (LString "EMapLit")))
(DFunDef false "nodeTag" ((PCon "ESetLit" PWild PWild)) (ELit (LString "ESetLit")))
(DFunDef false "nodeTag" ((PCon "EAsPat" PWild PWild)) (ELit (LString "EAsPat")))
(DFunDef false "nodeTag" ((PCon "EOrPat" PWild)) (ELit (LString "EOrPat")))
(DFunDef false "nodeTag" ((PCon "EMethodRef" PWild)) (ELit (LString "EMethodRef")))
(DFunDef false "nodeTag" ((PCon "EDictApp" PWild)) (ELit (LString "EDictApp")))
(DFunDef false "nodeTag" (PWild) (ELit (LString "?")))
