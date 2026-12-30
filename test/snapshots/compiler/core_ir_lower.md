# META
source_lines=1233
stages=DESUGAR,MARK
# SOURCE
-- The lowering of the elaborated AST to Core IR (`core_ir.mdk`): surface operators
-- become primitive forms, annotations are erased, and the routes the typechecker solved
-- are read out of its evidence into `CMethod` and `CDict`.

import frontend.route.{instanceRoute, mapRoute}
import types.symbol_origins.{
  SymbolOrigins, SymbolOrigin(..), originKey, functionOrigin,
  singleProgramOrigins
}
import ir.match_decision.{armCandidates, eraseBytePat}
import ir.let_group.{nestLetGroup}
import ir.core_specialize.{specializeWithReport, defaultSpecializeBudget}
import ir.core_pass.{
  CorePass(..), PassConfig(..), PassRun(..), defaultPassConfig, runPasses
}
import frontend.ast.{
  unplaced, variantArity, noBinderId, BinderId(..), Lit(..), Loc(..), noDeclLoc,
  Pat(..), Expr(..), Arm(..), Guard(..), DoStmt(..), FieldAssign(..),
  LetBind(..), FunClause(..), Addr(..), Decl(..), Ty(..), IfaceMethod(..),
  MethodDefault(..), ImplMethod(..), OpPlace(..), Route(..), TyConOrigin(..),
  ifaceIdentity, defaultReceiverDict, patHasOr, orCandidates, paramCandidates,
  armHasOr
}
-- B-2.2-e: the ONE route-word mint.  There is no `eval.eval.implKeyOf` mirror:
-- both sides of the dict-word seam call `route_key.implRouteKeyWord` with the
-- impl's own `implOrigin`.
import types.route_key.{
  implRouteKeyWord, ifaceWordOf, evDictRoutesIn, evMethodRoutesIn, evSiteHeadIn,
  evSiteScalarIn
}
import ir.core_walk.{mapChildren}
import ir.core_ir.{
  CExpr(..), MethodEvidence(..), ifaceWordOfKey, CArm(..), CGuard(..),
  CStmt(..), CField(..), CBind(..), CClause(..), CImplEntry(..), CImplBody(..),
  noImplSym, CProgram(..), noDeclFacts, CallMode(..), CallSite(..), mkApp,
  leadingDictParams, FailSite(..), LinkedRows(..), LinkedInstance(..),
  noLinkedRows
}
import types.disposition.{DispositionTable, ifaceSuperCount, inheritorsOf}
import types.program_facts.{ProgramFacts(..)}
import types.dispatch_keys.{
  buildCtorToType, buildIfaceDispatch, tyvarsInArgs, headTyconHead
}
import types.expr_loc.{exprStartLoc, isNoLoc}
import list.{take, drop, range}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omHasKey, omLookup, omFromNames
}
import types.private_mangle.{displayCtorName}
import support.util.{
  listLen, allList, anyList, noneHeadTag, isEmptyL, fallthroughName
}
import ir.binder_stamps.{Lowering(..)}
import ir.instance_symbols.{stampImplSymbolsWith}
import ir.let_checks.{noLetCheck, refoldBind, refoldImpl}
import ir.lower_passes.{
  emitPassCtx, passesUpTo, projectOrigins, PassCtx(..), programOrPanic,
  interpPasses, emitPasses, emitPassesWith
}
import ir.match_tree.{
  armTreeable, eraseMissPat, eraseByteArm, compileArmsC, decisionOver
}
import ir.method_facts.{
  instanceReqCounts, declaredMethodArities, declaredArityOr,
  methodContextSlotCounts
}
import ir.trap_sites.{siteTrapCalls}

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
  CLet False (PVar name unplaced noBinderId) e (body (CVar name AGlobal))

-- (f >> g) ≡ \x -> g (f x).  composeLam first second ≡ \x -> second (first x).
composeLam : CExpr -> CExpr -> CExpr
composeLam first second =
  CLam
    [PVar composeVar unplaced noBinderId]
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
  | any armOr arms = decisionOver (NoArm site) cscrut (lowerOrArms facts 0 arms)
  | allList armTreeable arms =
    decisionOver (NoArm site) cscrut (map (lowerArm facts) arms)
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
    (PVar variantBaseTemp unplaced noBinderId)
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
    (PVar v unplaced noBinderId, [(v, p)]) :: orParamNames (i + 1) rest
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
  decisionOver site scrut (candidateArms facts 0 cands body ++ tail)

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
patMayFail (PAs _ _ _ p | PLoc _ p) = patMayFail p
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
      pcRegionFunctions = [],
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
      pcRegionFunctions = [],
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
      (ImplFacts
        facts
        (positionsIndex (buildIfaceDispatch prog))
        (instanceReqCounts prog)
        (declaredMethodArities prog)
        (heirsOf linked prog))
      dispositions
      prog
  let symbols = projectOrigins origins groups ctorTypes impls
  stampImplSymbolsWith
    (isSome linked.linkedUnit)
    pins
    (CProgram groups (ctorArities prog) ctorTypes impls (methodContextSlotCounts
      prog) { noDeclFacts |
      factSymbolOrigins = Some symbols,
    })

-- ── the lowering the emitters read ────────────────────────────────────────
-- Neither emitter has a case for a record pattern: a record is a cell laid out as a
-- constructor's, so `rewriteProgramRecPats` turns `PRec "T" fields` into a `PCon`
-- with one sub-pattern per declared field of `T`, in the order the cell stores them.
--
-- `core_ir_eval` must not be given that program.  It holds a record as a by-name
-- `VRecord` when `ctorFieldOrdersRef` has no row for the constructor, and a `PCon`
-- never matches one; its own `PRec` case matches either value.  So the rewrite is in
-- this lowering and not in `lowerProgramWithFacts`.
--
-- A whole program is lowered here (`wholeProgram`); a caller that lowers one half of
-- a split build passes its own config to `lowerProgramEmitChecked`.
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

-- The emitting lowering of one unit of a program emitted a unit at a time,
-- against the rows [linked] of the units before it.  The second program is the
-- unit as the optimising passes left it, before the passes that prepare it for
-- a backend: the bodies it exposes to the units after it
-- (`core_ir.exposeBodies`).  The third is the unit before any pass.  A fault
-- panics naming its pass.
export
lowerUnit : LinkedRows ->
  PassConfig ->
  ProgramFacts ->
  List Decl ->
  (CProgram, CProgram, CProgram)
lowerUnit linked config facts prog =
  let unitConfig = { config | wholeProgram = False }
  let sited = siteTrapCalls facts linked prog
  let lowered = lowerProgramWith facts facts.pfDispositions [] linked sited
  let ctx = emitPassCtx unitConfig linked facts sited prog lowered
  let (optimising, preparing) = passesUpTo "direct-sole-impl" emitPasses []
  let optimised = programOrPanic (runPasses unitConfig ctx optimising lowered)
  (
    programOrPanic (runPasses unitConfig ctx preparing optimised),
    optimised,
    lowered,
  )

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
    (lowerImplsRaw
      (ImplFacts facts (positionsIndex disp) reqCounts arities (_ => True))
      dispositions
      prog)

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

-- What the lowering of a program's impls and inherited defaults reads.
data ImplFacts = ImplFacts {
  implProgram : ProgramFacts,
  implPositions : PositionsIndex,
  -- each instance's `requires` count, by its key
  implReqCounts : OrdMap Int,
  -- `declaredMethodArities`
  implArities : OrdMap Int,
  -- `heirsOf`
  implHeir : String -> Bool,
}

lowerImplsRaw : ImplFacts ->
  Option DispositionTable ->
  List Decl ->
  List CImplEntry
lowerImplsRaw facts dispositions prog =
  flatMap (lowerDeclImpl facts dispositions) prog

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

lowerDeclImpl : ImplFacts -> Option DispositionTable -> Decl -> List CImplEntry
lowerDeclImpl facts dt decl0 = go decl0
  where
    -- `DAttrib` wraps any declaration an attribute annotates, an impl included, and
    -- an attribute does not change which impls exist.
    go (DAttrib _ d) = go d
    -- `implOrigin` is part of the entry's key, which a call site states too;
    -- `eval.declImplEntries` reads it the same way.
    go (DImpl { iface = ifaceName, implOrigin = o, tys = typeArgs, methods, ... }) =
      flatMap (lowerImplMethod facts o ifaceName typeArgs) methods
    -- An interface lowers one entry for each default per instance the table says
    -- inherits it, so no engine is left to choose a default.  They are lowered with
    -- the interface because the body's names resolve in its module.
    go (DInterface { name = ifaceName, ifaceOrigin = o, methods, ... }) =
      match dt
        Some t => flatMap (lowerInheritedDefault facts t o ifaceName) methods
        None => []
    go _ = []

lowerImplMethod : ImplFacts ->
  TyConOrigin ->
  String ->
  List Ty ->
  ImplMethod ->
  List CImplEntry
lowerImplMethod facts o ifaceName typeArgs (ImplMethod mname pats body) =
  let tag = optionOr noneHeadTag (headTyconHead typeArgs)
  let key = implRouteKeyWord o ifaceName typeArgs None
  -- `eval.implMethodEntry` asks for the same positions; the two must agree.
  let positions =
    positionsOf facts.implPositions (ifaceIdentity o ifaceName) ifaceName mname
  map
    (clause =>
      CImplEntry
        mname
        (tyvarsInArgs typeArgs)
        (declaredArityOr
          facts.implArities
          (ifaceWordOfKey key)
          mname
          (fst clause))
        (CImplTagged
          tag
          key
          (ifaceWordOf o ifaceName)
          noImplSym
          positions
          (fst clause)
          (snd clause)))
    (lowerOrClause facts.implProgram pats body)

lowerInheritedDefault : ImplFacts ->
  DispositionTable ->
  TyConOrigin ->
  String ->
  IfaceMethod ->
  List CImplEntry
lowerInheritedDefault _ _ _ _ (IfaceMethod _ _ None _) = []
lowerInheritedDefault facts dt o ifaceName (IfaceMethod mname _ (Some (MethodDefault clauses)) _) =
  flatMap
    (c => match c
      FunClause pats body =>
        lowerDefaultClause facts dt o ifaceName mname pats body)
    clauses

lowerDefaultClause : ImplFacts ->
  DispositionTable ->
  TyConOrigin ->
  String ->
  String ->
  List Pat ->
  Expr ->
  List CImplEntry
lowerDefaultClause facts dt o ifaceName mname pats body =
  let ifaceWord = ifaceWordOf o ifaceName
  let heirs =
    filter
      (shape => facts.implHeir shape.isWord)
      (inheritorsOf ifaceWord mname dt)
  if isEmptyL heirs then
    []
  else
    let positions =
      positionsOf
        facts.implPositions
        (ifaceIdentity o ifaceName)
        ifaceName
        mname
    let nMethodDicts = leadingDictParams pats
    let receiver = "$dict_\{mname}_\{intToString nMethodDicts}"
    let clauses =
      lowerErasedClause
        facts.implProgram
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
            (optionOr 0 (omLookup shape.isWord facts.implReqCounts)),
      }
    flatMap
      (clause =>
        let params =
          take nMethodDicts pats
            ++ [PVar receiver unplaced noBinderId]
            ++ fst clause
        map
          (shape =>
            CImplEntry
              mname
              (tyvarsInArgs shape.isTys)
              (declaredArityOr facts.implArities ifaceWord mname params)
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
        (instanceRoute row.drWord [] row.drSupers)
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
specializeRow row e = mapChildren (specializeRow row) e

-- the receiver itself, not a projection of it
isReceiverRoute : DefaultRow -> Route -> Bool
isReceiverRoute row (RDict d) = d == row.drSelf
isReceiverRoute row (RDictFwd d) = d == row.drSelf
isReceiverRoute _ _ = False

renameReceiver : DefaultRow -> Route -> Route
renameReceiver row = mapRoute renamed
  where
    renamed (RDict d) = RDict (if d == row.drSelf then row.drReceiver else d)
    renamed (RDictFwd d) =
      RDictFwd (if d == row.drSelf then row.drReceiver else d)
    renamed route = route

-- a default body's leading lambda parameters, and the body under them
lamParams : Expr -> List Pat
lamParams (ELoc _ e) = lamParams e
lamParams (ELam ps _) = ps
lamParams _ = []

underLam : Expr -> Expr
underLam (ELoc _ e) = underLam e
underLam (ELam _ b) = b
underLam e = e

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
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "mapRoute" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigins" false) (mem "SymbolOrigin" true) (mem "originKey" false) (mem "functionOrigin" false) (mem "singleProgramOrigins" false))))
(DUse false (UseGroup ("ir" "match_decision") ((mem "armCandidates" false) (mem "eraseBytePat" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "nestLetGroup" false))))
(DUse false (UseGroup ("ir" "core_specialize") ((mem "specializeWithReport" false) (mem "defaultSpecializeBudget" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "CorePass" true) (mem "PassConfig" true) (mem "PassRun" true) (mem "defaultPassConfig" false) (mem "runPasses" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "variantArity" false) (mem "noBinderId" false) (mem "BinderId" true) (mem "Lit" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "Pat" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "DoStmt" true) (mem "FieldAssign" true) (mem "LetBind" true) (mem "FunClause" true) (mem "Addr" true) (mem "Decl" true) (mem "Ty" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "OpPlace" true) (mem "Route" true) (mem "TyConOrigin" true) (mem "ifaceIdentity" false) (mem "defaultReceiverDict" false) (mem "patHasOr" false) (mem "orCandidates" false) (mem "paramCandidates" false) (mem "armHasOr" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false) (mem "evDictRoutesIn" false) (mem "evMethodRoutesIn" false) (mem "evSiteHeadIn" false) (mem "evSiteScalarIn" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapChildren" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "ifaceWordOfKey" false) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "noImplSym" false) (mem "CProgram" true) (mem "noDeclFacts" false) (mem "CallMode" true) (mem "CallSite" true) (mem "mkApp" false) (mem "leadingDictParams" false) (mem "FailSite" true) (mem "LinkedRows" true) (mem "LinkedInstance" true) (mem "noLinkedRows" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false) (mem "ifaceSuperCount" false) (mem "inheritorsOf" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false) (mem "buildIfaceDispatch" false) (mem "tyvarsInArgs" false) (mem "headTyconHead" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "exprStartLoc" false) (mem "isNoLoc" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "drop" false) (mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "displayCtorName" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "noneHeadTag" false) (mem "isEmptyL" false) (mem "fallthroughName" false))))
(DUse false (UseGroup ("ir" "binder_stamps") ((mem "Lowering" true))))
(DUse false (UseGroup ("ir" "instance_symbols") ((mem "stampImplSymbolsWith" false))))
(DUse false (UseGroup ("ir" "let_checks") ((mem "noLetCheck" false) (mem "refoldBind" false) (mem "refoldImpl" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "emitPassCtx" false) (mem "passesUpTo" false) (mem "projectOrigins" false) (mem "PassCtx" true) (mem "programOrPanic" false) (mem "interpPasses" false) (mem "emitPasses" false) (mem "emitPassesWith" false))))
(DUse false (UseGroup ("ir" "match_tree") ((mem "armTreeable" false) (mem "eraseMissPat" false) (mem "eraseByteArm" false) (mem "compileArmsC" false) (mem "decisionOver" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "instanceReqCounts" false) (mem "declaredMethodArities" false) (mem "declaredArityOr" false) (mem "methodContextSlotCounts" false))))
(DUse false (UseGroup ("ir" "trap_sites") ((mem "siteTrapCalls" false))))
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
(DFunDef false "formedFirst" ((PVar "name") (PVar "e") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "e")) (EApp (EVar "body") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")))))
(DTypeSig false "composeLam" (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "composeLam" ((PVar "first") (PVar "second")) (EApp (EApp (EVar "CLam") (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "composeVar")) (EVar "unplaced")) (EVar "noBinderId")))) (EApp (EApp (EVar "mkApp") (EVar "second")) (EListLit (EApp (EApp (EVar "mkApp") (EVar "first")) (EListLit (EApp (EApp (EVar "CVar") (EVar "composeVar")) (EVar "AGlobal"))))))))
(DTypeSig false "lowerArm" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Arm") (TyCon "CArm"))))
(DFunDef false "lowerArm" ((PVar "facts") (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EVar "map") (EApp (EVar "lowerGuard") (EVar "facts"))) (EVar "guards"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))))
(DTypeSig false "lowerGuard" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Guard") (TyCon "CGuard"))))
(DFunDef false "lowerGuard" ((PVar "facts") (PCon "GBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerGuard" ((PVar "facts") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EApp (EVar "eraseBytePat") (EVar "p"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DTypeSig false "lowerMatch" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CExpr"))))))
(DFunDef false "lowerMatch" ((PVar "facts") (PVar "site") (PVar "cscrut") (PVar "rawArms")) (EBlock (DoLet false false (PVar "arms") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "eraseMissPat") (EVar "eraseByteArm"))) (EVar "rawArms"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "lowerMatchErased") (EVar "facts")) (EVar "site")) (EVar "cscrut")) (EVar "arms")))))
(DTypeSig false "lowerMatchErased" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CExpr"))))))
(DFunDef false "lowerMatchErased" ((PVar "facts") (PVar "site") (PVar "cscrut") (PVar "arms")) (EIf (EApp (EApp (EVar "any") (EVar "armOr")) (EVar "arms")) (EApp (EApp (EApp (EVar "decisionOver") (EApp (EVar "NoArm") (EVar "site"))) (EVar "cscrut")) (EApp (EApp (EApp (EVar "lowerOrArms") (EVar "facts")) (ELit (LInt 0))) (EVar "arms"))) (EIf (EApp (EApp (EVar "allList") (EVar "armTreeable")) (EVar "arms")) (EApp (EApp (EApp (EVar "decisionOver") (EApp (EVar "NoArm") (EVar "site"))) (EVar "cscrut")) (EApp (EApp (EVar "map") (EApp (EVar "lowerArm") (EVar "facts"))) (EVar "arms"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "CMatch") (EVar "cscrut")) (EApp (EApp (EVar "map") (EApp (EVar "lowerArm") (EVar "facts"))) (EVar "arms"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "letDecision" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "letDecision" ((PVar "facts") (PVar "site") (PVar "rawPat") (PVar "scrut") (PVar "body")) (EBlock (DoLet false false (PVar "pat") (EApp (EVar "eraseBytePat") (EVar "rawPat"))) (DoLet false false (PVar "arms") (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EListLit)))) (EApp (EVar "orCandidates") (EVar "pat")))) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EApp (EVar "LetRefuted") (EVar "site"))) (EVar "arms"))))))
(DTypeSig false "variantUpdateDecision" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr")))))))
(DFunDef false "variantUpdateDecision" ((PVar "site") (PVar "con") (PVar "org") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "temp") (EApp (EApp (EVar "CVar") (EVar "variantBaseTemp")) (EVar "AGlobal"))) (DoLet false false (PVar "arms") (EListLit (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "con")) (EVar "org")) (EListLit)) (EVar "False"))) (EListLit)) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "temp")) (EVar "fields"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "variantBaseTemp")) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "base")) (EApp (EApp (EApp (EVar "CDecision") (EVar "temp")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EApp (EApp (EVar "VariantMiss") (EVar "site")) (EApp (EVar "displayCtorName") (EVar "con")))) (EVar "arms")))))))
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
(DFunDef false "orParamNames" ((PVar "i") (PCons (PVar "p") (PVar "rest"))) (EIf (EApp (EVar "patHasOr") (EVar "p")) (EBlock (DoLet false false (PVar "v") (EBinOp "++" (ELit (LString "$or")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "PVar") (EVar "v")) (EVar "unplaced")) (EVar "noBinderId")) (EListLit (ETuple (EVar "v") (EVar "p")))) (EApp (EApp (EVar "orParamNames") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "p") (EListLit)) (EApp (EApp (EVar "orParamNames") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "orDecision" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "FailSite") (TyFun (TyCon "CExpr") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr"))))))))
(DFunDef false "orDecision" ((PVar "facts") (PVar "site") (PVar "scrut") (PVar "pat") (PVar "body") (PVar "tail")) (EBlock (DoLet false false (PVar "cands") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EListLit)))) (EApp (EVar "orCandidates") (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "decisionOver") (EVar "site")) (EVar "scrut")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (ELit (LInt 0))) (EVar "cands")) (EVar "body")) (EVar "tail"))))))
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
(DFunDef false "patMayFail" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patMayFail") (EVar "p")))
(DFunDef false "patMayFail" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patMayFail")) (EVar "ps")))
(DFunDef false "patMayFail" ((POr (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild))) (EVar "True"))
(DTypeSig false "lowerStmts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "lowerStmts" (PWild (PList)) (EListLit))
(DFunDef false "lowerStmts" ((PVar "facts") (PCons (PCon "DoLet" PWild (PCon "False") (PVar "pat") (PVar "e") (PVar "site")) (PVar "rest"))) (EIf (EApp (EVar "patMayFail") (EVar "pat")) (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EApp (EApp (EApp (EVar "letDecision") (EVar "facts")) (EVar "site")) (EVar "pat")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lowerStmts" ((PVar "facts") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "lowerStmt") (EVar "facts")) (EVar "s")) (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "rest"))))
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
(DFunDef false "lowerProgramWithFactsConfigured" ((PVar "config") (PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "prog")) (fa "pcLowering" (EVar "UntypedLowering")) (fa "pcFieldOrders" (EListLit)) (fa "pcNoInline" (EListLit)) (fa "pcWholeProgram" (EVar "False")) (fa "pcInterpreted" (EVar "False")) (fa "pcJitted" (EVar "False")) (fa "pcClosedRoots" (EVar "None")) (fa "pcRegionFunctions" (EListLit)) (fa "pcLinked" (EVar "noLinkedRows")) (fa "pcEntries" (EListLit))))) (EVar "interpPasses")) (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EVar "None")) (EListLit)) (EVar "noLinkedRows")) (EVar "prog"))))
(DTypeSig true "lowerTypedProgramWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))
(DFunDef false "lowerTypedProgramWith" ((PVar "facts") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EVar "lowerTypedProgramConfigured") (EVar "defaultPassConfig")) (EVar "facts")) (EVar "prog"))))
(DTypeSig true "lowerTypedProgramConfigured" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun")))))
(DFunDef false "lowerTypedProgramConfigured" ((PVar "config") (PVar "facts") (PVar "prog")) (EBlock (DoLet false false (PVar "dispositions") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "disposition table: no elaboration has published one"))) (EFieldAccess (EVar "facts") "pfDispositions"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "prog")) (fa "pcLowering" (EVar "TypedLowering")) (fa "pcFieldOrders" (EListLit)) (fa "pcNoInline" (EListLit)) (fa "pcWholeProgram" (EVar "False")) (fa "pcInterpreted" (EVar "False")) (fa "pcJitted" (EVar "False")) (fa "pcClosedRoots" (EVar "None")) (fa "pcRegionFunctions" (EListLit)) (fa "pcLinked" (EVar "noLinkedRows")) (fa "pcEntries" (EListLit))))) (EVar "interpPasses")) (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EApp (EVar "Some") (EVar "dispositions"))) (EListLit)) (EVar "noLinkedRows")) (EVar "prog"))))))
(DTypeSig false "lowerProgramWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram")))))))
(DFunDef false "lowerProgramWith" ((PVar "facts") (PVar "dispositions") (PVar "pins") (PVar "linked") (PVar "prog")) (EBlock (DoLet false false (PVar "origins") (EApp (EApp (EVar "originsFor") (EVar "facts")) (EVar "prog"))) (DoLet false false (PVar "groups") (EApp (EApp (EVar "lowerGroupsRaw") (EVar "facts")) (EVar "prog"))) (DoLet false false (PVar "ctorTypes") (EApp (EVar "buildCtorToType") (EVar "prog"))) (DoLet false false (PVar "impls") (EApp (EApp (EApp (EVar "lowerImplsRaw") (EApp (EApp (EApp (EApp (EApp (EVar "ImplFacts") (EVar "facts")) (EApp (EVar "positionsIndex") (EApp (EVar "buildIfaceDispatch") (EVar "prog")))) (EApp (EVar "instanceReqCounts") (EVar "prog"))) (EApp (EVar "declaredMethodArities") (EVar "prog"))) (EApp (EApp (EVar "heirsOf") (EVar "linked")) (EVar "prog")))) (EVar "dispositions")) (EVar "prog"))) (DoLet false false (PVar "symbols") (EApp (EApp (EApp (EApp (EVar "projectOrigins") (EVar "origins")) (EVar "groups")) (EVar "ctorTypes")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EVar "stampImplSymbolsWith") (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit"))) (EVar "pins")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EApp (EVar "ctorArities") (EVar "prog"))) (EVar "ctorTypes")) (EVar "impls")) (EApp (EVar "methodContextSlotCounts") (EVar "prog"))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (EVar "symbols"))))))))))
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
(DTypeSig true "lowerUnit" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "CProgram") (TyCon "CProgram") (TyCon "CProgram")))))))
(DFunDef false "lowerUnit" ((PVar "linked") (PVar "config") (PVar "facts") (PVar "prog")) (EBlock (DoLet false false (PVar "unitConfig") (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False"))))) (DoLet false false (PVar "sited") (EApp (EApp (EApp (EVar "siteTrapCalls") (EVar "facts")) (EVar "linked")) (EVar "prog"))) (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EFieldAccess (EVar "facts") "pfDispositions")) (EListLit)) (EVar "linked")) (EVar "sited"))) (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPassCtx") (EVar "unitConfig")) (EVar "linked")) (EVar "facts")) (EVar "sited")) (EVar "prog")) (EVar "lowered"))) (DoLet false false (PTuple (PVar "optimising") (PVar "preparing")) (EApp (EApp (EApp (EVar "passesUpTo") (ELit (LString "direct-sole-impl"))) (EVar "emitPasses")) (EListLit))) (DoLet false false (PVar "optimised") (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "unitConfig")) (EVar "ctx")) (EVar "optimising")) (EVar "lowered")))) (DoExpr (ETuple (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "unitConfig")) (EVar "ctx")) (EVar "preparing")) (EVar "optimised"))) (EVar "optimised") (EVar "lowered")))))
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
(DTypeSig true "lowerImplsWithFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))))))
(DFunDef false "lowerImplsWithFacts" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dispositions") (PVar "prog")) (EApp (EApp (EVar "map") (EApp (EVar "refoldImpl") (EVar "noLetCheck"))) (EApp (EApp (EApp (EVar "lowerImplsRaw") (EApp (EApp (EApp (EApp (EApp (EVar "ImplFacts") (EVar "facts")) (EApp (EVar "positionsIndex") (EVar "disp"))) (EVar "reqCounts")) (EVar "arities")) (ELam (PWild) (EVar "True")))) (EVar "dispositions")) (EVar "prog"))))
(DTypeSig false "heirsOf" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "heirsOf" ((PVar "linked") (PVar "prog")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "declaredInstanceWords") (EVar "prog"))) (DoExpr (ELam ((PVar "word")) (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "own"))))) (EBlock (DoLet false false (PVar "owned") (EApp (EVar "linkedInstanceKeys") (EVar "linked"))) (DoExpr (ELam ((PVar "word")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "owned"))))))))
(DTypeSig false "declaredInstanceWords" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "declaredInstanceWords" ((PVar "prog")) (ELetGroup ((lgb "wordOf" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "wordOf") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs"))) true)) (EListLit (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None")))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "wordOf")) (EVar "prog"))) (EVar "omEmpty"))))
(DData Private "ImplFacts" () ((variant "ImplFacts" (ConNamed (field "implProgram" (TyCon "ProgramFacts")) (field "implPositions" (TyCon "PositionsIndex")) (field "implReqCounts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "implArities" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "implHeir" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DTypeSig false "lowerImplsRaw" (TyFun (TyCon "ImplFacts") (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "lowerImplsRaw" ((PVar "facts") (PVar "dispositions") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "lowerDeclImpl") (EVar "facts")) (EVar "dispositions"))) (EVar "prog")))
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
(DTypeSig false "lowerDeclImpl" (TyFun (TyCon "ImplFacts") (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "lowerDeclImpl" ((PVar "facts") (PVar "dt") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs")) (rf "methods" None)) true)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "lowerImplMethod") (EVar "facts")) (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs"))) (EVar "methods"))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EMatch (EVar "dt") (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "lowerInheritedDefault") (EVar "facts")) (EVar "t")) (EVar "o")) (EVar "ifaceName"))) (EVar "methods"))) (arm (PCon "None") () (EListLit)))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "lowerImplMethod" (TyFun (TyCon "ImplFacts") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "lowerImplMethod" ((PVar "facts") (PVar "o") (PVar "ifaceName") (PVar "typeArgs") (PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs")))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None"))) (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "positionsOf") (EFieldAccess (EVar "facts") "implPositions")) (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "clause")) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "mname")) (EApp (EVar "tyvarsInArgs") (EVar "typeArgs"))) (EApp (EApp (EApp (EApp (EVar "declaredArityOr") (EFieldAccess (EVar "facts") "implArities")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "mname")) (EApp (EVar "fst") (EVar "clause")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "noImplSym")) (EVar "positions")) (EApp (EVar "fst") (EVar "clause"))) (EApp (EVar "snd") (EVar "clause")))))) (EApp (EApp (EApp (EVar "lowerOrClause") (EFieldAccess (EVar "facts") "implProgram")) (EVar "pats")) (EVar "body"))))))
(DTypeSig false "lowerInheritedDefault" (TyFun (TyCon "ImplFacts") (TyFun (TyCon "DispositionTable") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "lowerInheritedDefault" (PWild PWild PWild PWild (PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
(DFunDef false "lowerInheritedDefault" ((PVar "facts") (PVar "dt") (PVar "o") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerDefaultClause") (EVar "facts")) (EVar "dt")) (EVar "o")) (EVar "ifaceName")) (EVar "mname")) (EVar "pats")) (EVar "body")))))) (EVar "clauses")))
(DTypeSig false "lowerDefaultClause" (TyFun (TyCon "ImplFacts") (TyFun (TyCon "DispositionTable") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))
(DFunDef false "lowerDefaultClause" ((PVar "facts") (PVar "dt") (PVar "o") (PVar "ifaceName") (PVar "mname") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "ifaceWord") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (DoLet false false (PVar "heirs") (EApp (EApp (EVar "filter") (ELam ((PVar "shape")) (EApp (EFieldAccess (EVar "facts") "implHeir") (EFieldAccess (EVar "shape") "isWord")))) (EApp (EApp (EApp (EVar "inheritorsOf") (EVar "ifaceWord")) (EVar "mname")) (EVar "dt")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "heirs")) (EListLit) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "positionsOf") (EFieldAccess (EVar "facts") "implPositions")) (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname"))) (DoLet false false (PVar "nMethodDicts") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoLet false false (PVar "receiver") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$dict_")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nMethodDicts")))) (ELit (LString "")))) (DoLet false false (PVar "clauses") (EApp (EApp (EApp (EVar "lowerErasedClause") (EFieldAccess (EVar "facts") "implProgram")) (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EBinOp "++" (EApp (EApp (EVar "drop") (EVar "nMethodDicts")) (EVar "pats")) (EApp (EVar "lamParams") (EVar "body"))))) (EApp (EVar "underLam") (EVar "body")))) (DoLet false false (PVar "spec") (ELam ((PVar "shape")) (ERecordCreate "DefaultRow" ((fa "drSelf" (EApp (EVar "defaultReceiverDict") (EVar "mname"))) (fa "drReceiver" (EVar "receiver")) (fa "drIface" (EVar "ifaceWord")) (fa "drWord" (EFieldAccess (EVar "shape") "isWord")) (fa "drSupers" (EApp (EApp (EApp (EVar "receiverFields") (EVar "receiver")) (ELit (LInt 0))) (EApp (EApp (EVar "ifaceSuperCount") (EVar "ifaceWord")) (EVar "dt")))) (fa "drReqs" (EApp (EApp (EApp (EVar "receiverFields") (EVar "receiver")) (EApp (EApp (EVar "ifaceSuperCount") (EVar "ifaceWord")) (EVar "dt"))) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "shape") "isWord")) (EFieldAccess (EVar "facts") "implReqCounts"))))))))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "clause")) (EBlock (DoLet false false (PVar "params") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "take") (EVar "nMethodDicts")) (EVar "pats")) (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "receiver")) (EVar "unplaced")) (EVar "noBinderId")))) (EApp (EVar "fst") (EVar "clause")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "shape")) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "mname")) (EApp (EVar "tyvarsInArgs") (EFieldAccess (EVar "shape") "isTys"))) (EApp (EApp (EApp (EApp (EVar "declaredArityOr") (EFieldAccess (EVar "facts") "implArities")) (EVar "ifaceWord")) (EVar "mname")) (EVar "params"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceWord")) (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EFieldAccess (EVar "shape") "isTys")))) (EFieldAccess (EVar "shape") "isWord")) (EVar "noImplSym")) (EVar "positions")) (EVar "params")) (EApp (EApp (EVar "specializeRow") (EApp (EVar "spec") (EVar "shape"))) (EApp (EVar "snd") (EVar "clause"))))))) (EVar "heirs")))))) (EVar "clauses"))))))))
(DTypeSig false "orDefaultParams" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "orDefaultParams" ((PVar "facts") (PVar "rawPats") (PVar "body")) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EVar "map") (EVar "eraseBytePat")) (EVar "rawPats"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "patHasOr")) (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "orTested") (EVar "facts")) (EVar "pats")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))) (EListLit)) (ETuple (EVar "pats") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body")))))))
(DTypeSig false "orTested" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))))
(DFunDef false "orTested" ((PVar "facts") (PVar "pats") (PVar "body") (PVar "tail")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "scrut") (PVar "pat")) (EApp (EVar "orParams") (EVar "pats"))) (DoExpr (ETuple (EVar "params") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "orDecision") (EVar "facts")) (EApp (EVar "NoArm") (EVar "noDeclLoc"))) (EVar "scrut")) (EVar "pat")) (EVar "body")) (EVar "tail"))))))
(DData Private "DefaultRow" () ((variant "DefaultRow" (ConNamed (field "drSelf" (TyCon "String")) (field "drReceiver" (TyCon "String")) (field "drIface" (TyCon "String")) (field "drWord" (TyCon "String")) (field "drSupers" (TyApp (TyCon "List") (TyCon "Route"))) (field "drReqs" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DTypeSig false "receiverFields" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Route"))))))
(DFunDef false "receiverFields" ((PVar "recv") (PVar "from") (PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "RProj") (EApp (EVar "RDict") (EVar "recv"))) (EListLit (EVar "i"))))) (EApp (EApp (EVar "range") (EVar "from")) (EBinOp "+" (EVar "from") (EVar "n")))))
(DTypeSig false "specializeRow" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "iface") (EFieldAccess (EVar "row") "drIface")) (EApp (EApp (EVar "isReceiverRoute") (EVar "row")) (EVar "route"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EApp (EApp (EApp (EVar "instanceRoute") (EFieldAccess (EVar "row") "drWord")) (EListLit)) (EFieldAccess (EVar "row") "drSupers"))) (EFieldAccess (EVar "row") "drReqs")) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "methRoutes")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EApp (EApp (EVar "renameReceiver") (EVar "row")) (EVar "route"))) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "implRoutes"))) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "methRoutes"))))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "routes"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CVar" (PVar "x") (PVar "addr"))) (EIf (EBinOp "==" (EVar "x") (EFieldAccess (EVar "row") "drSelf")) (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "row") "drReceiver")) (EVar "addr")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr"))))
(DFunDef false "specializeRow" ((PVar "row") (PVar "e")) (EApp (EApp (EVar "mapChildren") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "e")))
(DTypeSig false "isReceiverRoute" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "Route") (TyCon "Bool"))))
(DFunDef false "isReceiverRoute" ((PVar "row") (PCon "RDict" (PVar "d"))) (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")))
(DFunDef false "isReceiverRoute" ((PVar "row") (PCon "RDictFwd" (PVar "d"))) (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")))
(DFunDef false "isReceiverRoute" (PWild PWild) (EVar "False"))
(DTypeSig false "renameReceiver" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "renameReceiver" ((PVar "row")) (ELetGroup ((lgb "renamed" (clause ((PCon "RDict" (PVar "d"))) (EApp (EVar "RDict") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")) (EFieldAccess (EVar "row") "drReceiver") (EVar "d")))) (clause ((PCon "RDictFwd" (PVar "d"))) (EApp (EVar "RDictFwd") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")) (EFieldAccess (EVar "row") "drReceiver") (EVar "d")))) (clause ((PVar "route")) (EVar "route")))) (EApp (EVar "mapRoute") (EVar "renamed"))))
(DTypeSig false "lamParams" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "lamParams" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "lamParams") (EVar "e")))
(DFunDef false "lamParams" ((PCon "ELam" (PVar "ps") PWild)) (EVar "ps"))
(DFunDef false "lamParams" (PWild) (EListLit))
(DTypeSig false "underLam" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "underLam" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "underLam") (EVar "e")))
(DFunDef false "underLam" ((PCon "ELam" PWild (PVar "b"))) (EVar "b"))
(DFunDef false "underLam" ((PVar "e")) (EVar "e"))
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
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "mapRoute" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigins" false) (mem "SymbolOrigin" true) (mem "originKey" false) (mem "functionOrigin" false) (mem "singleProgramOrigins" false))))
(DUse false (UseGroup ("ir" "match_decision") ((mem "armCandidates" false) (mem "eraseBytePat" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "nestLetGroup" false))))
(DUse false (UseGroup ("ir" "core_specialize") ((mem "specializeWithReport" false) (mem "defaultSpecializeBudget" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "CorePass" true) (mem "PassConfig" true) (mem "PassRun" true) (mem "defaultPassConfig" false) (mem "runPasses" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "variantArity" false) (mem "noBinderId" false) (mem "BinderId" true) (mem "Lit" true) (mem "Loc" true) (mem "noDeclLoc" false) (mem "Pat" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "DoStmt" true) (mem "FieldAssign" true) (mem "LetBind" true) (mem "FunClause" true) (mem "Addr" true) (mem "Decl" true) (mem "Ty" true) (mem "IfaceMethod" true) (mem "MethodDefault" true) (mem "ImplMethod" true) (mem "OpPlace" true) (mem "Route" true) (mem "TyConOrigin" true) (mem "ifaceIdentity" false) (mem "defaultReceiverDict" false) (mem "patHasOr" false) (mem "orCandidates" false) (mem "paramCandidates" false) (mem "armHasOr" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false) (mem "ifaceWordOf" false) (mem "evDictRoutesIn" false) (mem "evMethodRoutesIn" false) (mem "evSiteHeadIn" false) (mem "evSiteScalarIn" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapChildren" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "ifaceWordOfKey" false) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "noImplSym" false) (mem "CProgram" true) (mem "noDeclFacts" false) (mem "CallMode" true) (mem "CallSite" true) (mem "mkApp" false) (mem "leadingDictParams" false) (mem "FailSite" true) (mem "LinkedRows" true) (mem "LinkedInstance" true) (mem "noLinkedRows" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "DispositionTable" false) (mem "ifaceSuperCount" false) (mem "inheritorsOf" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false) (mem "buildIfaceDispatch" false) (mem "tyvarsInArgs" false) (mem "headTyconHead" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "exprStartLoc" false) (mem "isNoLoc" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "drop" false) (mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "displayCtorName" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "noneHeadTag" false) (mem "isEmptyL" false) (mem "fallthroughName" false))))
(DUse false (UseGroup ("ir" "binder_stamps") ((mem "Lowering" true))))
(DUse false (UseGroup ("ir" "instance_symbols") ((mem "stampImplSymbolsWith" false))))
(DUse false (UseGroup ("ir" "let_checks") ((mem "noLetCheck" false) (mem "refoldBind" false) (mem "refoldImpl" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "emitPassCtx" false) (mem "passesUpTo" false) (mem "projectOrigins" false) (mem "PassCtx" true) (mem "programOrPanic" false) (mem "interpPasses" false) (mem "emitPasses" false) (mem "emitPassesWith" false))))
(DUse false (UseGroup ("ir" "match_tree") ((mem "armTreeable" false) (mem "eraseMissPat" false) (mem "eraseByteArm" false) (mem "compileArmsC" false) (mem "decisionOver" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "instanceReqCounts" false) (mem "declaredMethodArities" false) (mem "declaredArityOr" false) (mem "methodContextSlotCounts" false))))
(DUse false (UseGroup ("ir" "trap_sites") ((mem "siteTrapCalls" false))))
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
(DFunDef false "formedFirst" ((PVar "name") (PVar "e") (PVar "body")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "name")) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "e")) (EApp (EVar "body") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")))))
(DTypeSig false "composeLam" (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "composeLam" ((PVar "first") (PVar "second")) (EApp (EApp (EVar "CLam") (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "composeVar")) (EVar "unplaced")) (EVar "noBinderId")))) (EApp (EApp (EVar "mkApp") (EVar "second")) (EListLit (EApp (EApp (EVar "mkApp") (EVar "first")) (EListLit (EApp (EApp (EVar "CVar") (EVar "composeVar")) (EVar "AGlobal"))))))))
(DTypeSig false "lowerArm" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Arm") (TyCon "CArm"))))
(DFunDef false "lowerArm" ((PVar "facts") (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EVar "eraseBytePat") (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerGuard") (EVar "facts"))) (EVar "guards"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))))
(DTypeSig false "lowerGuard" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Guard") (TyCon "CGuard"))))
(DFunDef false "lowerGuard" ((PVar "facts") (PCon "GBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DFunDef false "lowerGuard" ((PVar "facts") (PCon "GBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EApp (EVar "eraseBytePat") (EVar "p"))) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))))
(DTypeSig false "lowerMatch" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CExpr"))))))
(DFunDef false "lowerMatch" ((PVar "facts") (PVar "site") (PVar "cscrut") (PVar "rawArms")) (EBlock (DoLet false false (PVar "arms") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "eraseMissPat") (EVar "eraseByteArm"))) (EVar "rawArms"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "lowerMatchErased") (EVar "facts")) (EVar "site")) (EVar "cscrut")) (EVar "arms")))))
(DTypeSig false "lowerMatchErased" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "CExpr"))))))
(DFunDef false "lowerMatchErased" ((PVar "facts") (PVar "site") (PVar "cscrut") (PVar "arms")) (EIf (EApp (EApp (EDictApp "any") (EVar "armOr")) (EVar "arms")) (EApp (EApp (EApp (EVar "decisionOver") (EApp (EVar "NoArm") (EVar "site"))) (EVar "cscrut")) (EApp (EApp (EApp (EVar "lowerOrArms") (EVar "facts")) (ELit (LInt 0))) (EVar "arms"))) (EIf (EApp (EApp (EVar "allList") (EVar "armTreeable")) (EVar "arms")) (EApp (EApp (EApp (EVar "decisionOver") (EApp (EVar "NoArm") (EVar "site"))) (EVar "cscrut")) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerArm") (EVar "facts"))) (EVar "arms"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "CMatch") (EVar "cscrut")) (EApp (EApp (EMethodRef "map") (EApp (EVar "lowerArm") (EVar "facts"))) (EVar "arms"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "letDecision" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "Loc") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "letDecision" ((PVar "facts") (PVar "site") (PVar "rawPat") (PVar "scrut") (PVar "body")) (EBlock (DoLet false false (PVar "pat") (EApp (EVar "eraseBytePat") (EVar "rawPat"))) (DoLet false false (PVar "arms") (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EListLit)))) (EApp (EVar "orCandidates") (EVar "pat")))) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EApp (EVar "LetRefuted") (EVar "site"))) (EVar "arms"))))))
(DTypeSig false "variantUpdateDecision" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr")))))))
(DFunDef false "variantUpdateDecision" ((PVar "site") (PVar "con") (PVar "org") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "temp") (EApp (EApp (EVar "CVar") (EVar "variantBaseTemp")) (EVar "AGlobal"))) (DoLet false false (PVar "arms") (EListLit (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "con")) (EVar "org")) (EListLit)) (EVar "False"))) (EListLit)) (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "temp")) (EVar "fields"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "variantBaseTemp")) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "base")) (EApp (EApp (EApp (EVar "CDecision") (EVar "temp")) (EVar "arms")) (EApp (EApp (EVar "compileArmsC") (EApp (EApp (EVar "VariantMiss") (EVar "site")) (EApp (EVar "displayCtorName") (EVar "con")))) (EVar "arms")))))))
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
(DFunDef false "orParamNames" ((PVar "i") (PCons (PVar "p") (PVar "rest"))) (EIf (EApp (EVar "patHasOr") (EVar "p")) (EBlock (DoLet false false (PVar "v") (EBinOp "++" (ELit (LString "$or")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "PVar") (EVar "v")) (EVar "unplaced")) (EVar "noBinderId")) (EListLit (ETuple (EVar "v") (EVar "p")))) (EApp (EApp (EVar "orParamNames") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "p") (EListLit)) (EApp (EApp (EVar "orParamNames") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "orDecision" (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "FailSite") (TyFun (TyCon "CExpr") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CExpr"))))))))
(DFunDef false "orDecision" ((PVar "facts") (PVar "site") (PVar "scrut") (PVar "pat") (PVar "body") (PVar "tail")) (EBlock (DoLet false false (PVar "cands") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EListLit)))) (EApp (EVar "orCandidates") (EVar "pat")))) (DoExpr (EApp (EApp (EApp (EVar "decisionOver") (EVar "site")) (EVar "scrut")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "candidateArms") (EVar "facts")) (ELit (LInt 0))) (EVar "cands")) (EVar "body")) (EVar "tail"))))))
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
(DFunDef false "patMayFail" ((POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EVar "patMayFail") (EVar "p")))
(DFunDef false "patMayFail" ((PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EVar "patMayFail")) (EVar "ps")))
(DFunDef false "patMayFail" ((POr (PCon "PLit" PWild) (PCon "PCon" PWild PWild PWild) (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PRec" PWild PWild PWild PWild) (PCon "PAnn" PWild PWild))) (EVar "True"))
(DTypeSig false "lowerStmts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "lowerStmts" (PWild (PList)) (EListLit))
(DFunDef false "lowerStmts" ((PVar "facts") (PCons (PCon "DoLet" PWild (PCon "False") (PVar "pat") (PVar "e") (PVar "site")) (PVar "rest"))) (EIf (EApp (EVar "patMayFail") (EVar "pat")) (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EApp (EApp (EApp (EVar "letDecision") (EVar "facts")) (EVar "site")) (EVar "pat")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "e"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "lowerStmts" ((PVar "facts") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "lowerStmt") (EVar "facts")) (EVar "s")) (EApp (EApp (EVar "lowerStmts") (EVar "facts")) (EVar "rest"))))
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
(DFunDef false "lowerProgramWithFactsConfigured" ((PVar "config") (PVar "facts") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "prog")) (fa "pcLowering" (EVar "UntypedLowering")) (fa "pcFieldOrders" (EListLit)) (fa "pcNoInline" (EListLit)) (fa "pcWholeProgram" (EVar "False")) (fa "pcInterpreted" (EVar "False")) (fa "pcJitted" (EVar "False")) (fa "pcClosedRoots" (EVar "None")) (fa "pcRegionFunctions" (EListLit)) (fa "pcLinked" (EVar "noLinkedRows")) (fa "pcEntries" (EListLit))))) (EVar "interpPasses")) (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EVar "None")) (EListLit)) (EVar "noLinkedRows")) (EVar "prog"))))
(DTypeSig true "lowerTypedProgramWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram"))))
(DFunDef false "lowerTypedProgramWith" ((PVar "facts") (PVar "prog")) (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EVar "lowerTypedProgramConfigured") (EVar "defaultPassConfig")) (EVar "facts")) (EVar "prog"))))
(DTypeSig true "lowerTypedProgramConfigured" (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PassRun")))))
(DFunDef false "lowerTypedProgramConfigured" ((PVar "config") (PVar "facts") (PVar "prog")) (EBlock (DoLet false false (PVar "dispositions") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "disposition table: no elaboration has published one"))) (EFieldAccess (EVar "facts") "pfDispositions"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "config")) (ERecordCreate "PassCtx" ((fa "pcFacts" (EVar "facts")) (fa "pcDecls" (EVar "prog")) (fa "pcSited" (EVar "prog")) (fa "pcLowering" (EVar "TypedLowering")) (fa "pcFieldOrders" (EListLit)) (fa "pcNoInline" (EListLit)) (fa "pcWholeProgram" (EVar "False")) (fa "pcInterpreted" (EVar "False")) (fa "pcJitted" (EVar "False")) (fa "pcClosedRoots" (EVar "None")) (fa "pcRegionFunctions" (EListLit)) (fa "pcLinked" (EVar "noLinkedRows")) (fa "pcEntries" (EListLit))))) (EVar "interpPasses")) (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EApp (EVar "Some") (EVar "dispositions"))) (EListLit)) (EVar "noLinkedRows")) (EVar "prog"))))))
(DTypeSig false "lowerProgramWith" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))) (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CProgram")))))))
(DFunDef false "lowerProgramWith" ((PVar "facts") (PVar "dispositions") (PVar "pins") (PVar "linked") (PVar "prog")) (EBlock (DoLet false false (PVar "origins") (EApp (EApp (EVar "originsFor") (EVar "facts")) (EVar "prog"))) (DoLet false false (PVar "groups") (EApp (EApp (EVar "lowerGroupsRaw") (EVar "facts")) (EVar "prog"))) (DoLet false false (PVar "ctorTypes") (EApp (EVar "buildCtorToType") (EVar "prog"))) (DoLet false false (PVar "impls") (EApp (EApp (EApp (EVar "lowerImplsRaw") (EApp (EApp (EApp (EApp (EApp (EVar "ImplFacts") (EVar "facts")) (EApp (EVar "positionsIndex") (EApp (EVar "buildIfaceDispatch") (EVar "prog")))) (EApp (EVar "instanceReqCounts") (EVar "prog"))) (EApp (EVar "declaredMethodArities") (EVar "prog"))) (EApp (EApp (EVar "heirsOf") (EVar "linked")) (EVar "prog")))) (EVar "dispositions")) (EVar "prog"))) (DoLet false false (PVar "symbols") (EApp (EApp (EApp (EApp (EVar "projectOrigins") (EVar "origins")) (EVar "groups")) (EVar "ctorTypes")) (EVar "impls"))) (DoExpr (EApp (EApp (EApp (EVar "stampImplSymbolsWith") (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit"))) (EVar "pins")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EApp (EVar "ctorArities") (EVar "prog"))) (EVar "ctorTypes")) (EVar "impls")) (EApp (EVar "methodContextSlotCounts") (EVar "prog"))) (ERecordUpdate (EVar "noDeclFacts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (EVar "symbols"))))))))))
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
(DTypeSig true "lowerUnit" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "PassConfig") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "CProgram") (TyCon "CProgram") (TyCon "CProgram")))))))
(DFunDef false "lowerUnit" ((PVar "linked") (PVar "config") (PVar "facts") (PVar "prog")) (EBlock (DoLet false false (PVar "unitConfig") (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False"))))) (DoLet false false (PVar "sited") (EApp (EApp (EApp (EVar "siteTrapCalls") (EVar "facts")) (EVar "linked")) (EVar "prog"))) (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "lowerProgramWith") (EVar "facts")) (EFieldAccess (EVar "facts") "pfDispositions")) (EListLit)) (EVar "linked")) (EVar "sited"))) (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPassCtx") (EVar "unitConfig")) (EVar "linked")) (EVar "facts")) (EVar "sited")) (EVar "prog")) (EVar "lowered"))) (DoLet false false (PTuple (PVar "optimising") (PVar "preparing")) (EApp (EApp (EApp (EVar "passesUpTo") (ELit (LString "direct-sole-impl"))) (EVar "emitPasses")) (EListLit))) (DoLet false false (PVar "optimised") (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "unitConfig")) (EVar "ctx")) (EVar "optimising")) (EVar "lowered")))) (DoExpr (ETuple (EApp (EVar "programOrPanic") (EApp (EApp (EApp (EApp (EVar "runPasses") (EVar "unitConfig")) (EVar "ctx")) (EVar "preparing")) (EVar "optimised"))) (EVar "optimised") (EVar "lowered")))))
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
(DTypeSig true "lowerImplsWithFacts" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))))))
(DFunDef false "lowerImplsWithFacts" ((PVar "facts") (PVar "disp") (PVar "reqCounts") (PVar "arities") (PVar "dispositions") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EApp (EVar "refoldImpl") (EVar "noLetCheck"))) (EApp (EApp (EApp (EVar "lowerImplsRaw") (EApp (EApp (EApp (EApp (EApp (EVar "ImplFacts") (EVar "facts")) (EApp (EVar "positionsIndex") (EVar "disp"))) (EVar "reqCounts")) (EVar "arities")) (ELam (PWild) (EVar "True")))) (EVar "dispositions")) (EVar "prog"))))
(DTypeSig false "heirsOf" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "heirsOf" ((PVar "linked") (PVar "prog")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "linked") "linkedUnit")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "declaredInstanceWords") (EVar "prog"))) (DoExpr (ELam ((PVar "word")) (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "own"))))) (EBlock (DoLet false false (PVar "owned") (EApp (EVar "linkedInstanceKeys") (EVar "linked"))) (DoExpr (ELam ((PVar "word")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "owned"))))))))
(DTypeSig false "declaredInstanceWords" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "declaredInstanceWords" ((PVar "prog")) (ELetGroup ((lgb "wordOf" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "wordOf") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs"))) true)) (EListLit (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None")))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "wordOf")) (EVar "prog"))) (EVar "omEmpty"))))
(DData Private "ImplFacts" () ((variant "ImplFacts" (ConNamed (field "implProgram" (TyCon "ProgramFacts")) (field "implPositions" (TyCon "PositionsIndex")) (field "implReqCounts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "implArities" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "implHeir" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DTypeSig false "lowerImplsRaw" (TyFun (TyCon "ImplFacts") (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "lowerImplsRaw" ((PVar "facts") (PVar "dispositions") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "lowerDeclImpl") (EVar "facts")) (EVar "dispositions"))) (EVar "prog")))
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
(DTypeSig false "lowerDeclImpl" (TyFun (TyCon "ImplFacts") (TyFun (TyApp (TyCon "Option") (TyCon "DispositionTable")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "lowerDeclImpl" ((PVar "facts") (PVar "dt") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DImpl" ((rf "iface" (PVar "ifaceName")) (rf "implOrigin" (PVar "o")) (rf "tys" (PVar "typeArgs")) (rf "methods" None)) true)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "lowerImplMethod") (EVar "facts")) (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs"))) (EVar "methods"))) (clause ((PRec "DInterface" ((rf "name" (PVar "ifaceName")) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true)) (EMatch (EVar "dt") (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "lowerInheritedDefault") (EVar "facts")) (EVar "t")) (EVar "o")) (EVar "ifaceName"))) (EVar "methods"))) (arm (PCon "None") () (EListLit)))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "lowerImplMethod" (TyFun (TyCon "ImplFacts") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "lowerImplMethod" ((PVar "facts") (PVar "o") (PVar "ifaceName") (PVar "typeArgs") (PCon "ImplMethod" (PVar "mname") (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EVar "typeArgs")))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "o")) (EVar "ifaceName")) (EVar "typeArgs")) (EVar "None"))) (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "positionsOf") (EFieldAccess (EVar "facts") "implPositions")) (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "clause")) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "mname")) (EApp (EVar "tyvarsInArgs") (EVar "typeArgs"))) (EApp (EApp (EApp (EApp (EVar "declaredArityOr") (EFieldAccess (EVar "facts") "implArities")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "mname")) (EApp (EVar "fst") (EVar "clause")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (EVar "noImplSym")) (EVar "positions")) (EApp (EVar "fst") (EVar "clause"))) (EApp (EVar "snd") (EVar "clause")))))) (EApp (EApp (EApp (EVar "lowerOrClause") (EFieldAccess (EVar "facts") "implProgram")) (EVar "pats")) (EVar "body"))))))
(DTypeSig false "lowerInheritedDefault" (TyFun (TyCon "ImplFacts") (TyFun (TyCon "DispositionTable") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "lowerInheritedDefault" (PWild PWild PWild PWild (PCon "IfaceMethod" PWild PWild (PCon "None") PWild)) (EListLit))
(DFunDef false "lowerInheritedDefault" ((PVar "facts") (PVar "dt") (PVar "o") (PVar "ifaceName") (PCon "IfaceMethod" (PVar "mname") PWild (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PVar "pats") (PVar "body")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerDefaultClause") (EVar "facts")) (EVar "dt")) (EVar "o")) (EVar "ifaceName")) (EVar "mname")) (EVar "pats")) (EVar "body")))))) (EVar "clauses")))
(DTypeSig false "lowerDefaultClause" (TyFun (TyCon "ImplFacts") (TyFun (TyCon "DispositionTable") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))))
(DFunDef false "lowerDefaultClause" ((PVar "facts") (PVar "dt") (PVar "o") (PVar "ifaceName") (PVar "mname") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "ifaceWord") (EApp (EApp (EVar "ifaceWordOf") (EVar "o")) (EVar "ifaceName"))) (DoLet false false (PVar "heirs") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "shape")) (EApp (EFieldAccess (EVar "facts") "implHeir") (EFieldAccess (EVar "shape") "isWord")))) (EApp (EApp (EApp (EVar "inheritorsOf") (EVar "ifaceWord")) (EVar "mname")) (EVar "dt")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "heirs")) (EListLit) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EApp (EApp (EVar "positionsOf") (EFieldAccess (EVar "facts") "implPositions")) (EApp (EApp (EVar "ifaceIdentity") (EVar "o")) (EVar "ifaceName"))) (EVar "ifaceName")) (EVar "mname"))) (DoLet false false (PVar "nMethodDicts") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoLet false false (PVar "receiver") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$dict_")) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nMethodDicts")))) (ELit (LString "")))) (DoLet false false (PVar "clauses") (EApp (EApp (EApp (EVar "lowerErasedClause") (EFieldAccess (EVar "facts") "implProgram")) (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EBinOp "++" (EApp (EApp (EVar "drop") (EVar "nMethodDicts")) (EVar "pats")) (EApp (EVar "lamParams") (EVar "body"))))) (EApp (EVar "underLam") (EVar "body")))) (DoLet false false (PVar "spec") (ELam ((PVar "shape")) (ERecordCreate "DefaultRow" ((fa "drSelf" (EApp (EVar "defaultReceiverDict") (EVar "mname"))) (fa "drReceiver" (EVar "receiver")) (fa "drIface" (EVar "ifaceWord")) (fa "drWord" (EFieldAccess (EVar "shape") "isWord")) (fa "drSupers" (EApp (EApp (EApp (EVar "receiverFields") (EVar "receiver")) (ELit (LInt 0))) (EApp (EApp (EVar "ifaceSuperCount") (EVar "ifaceWord")) (EVar "dt")))) (fa "drReqs" (EApp (EApp (EApp (EVar "receiverFields") (EVar "receiver")) (EApp (EApp (EVar "ifaceSuperCount") (EVar "ifaceWord")) (EVar "dt"))) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "shape") "isWord")) (EFieldAccess (EVar "facts") "implReqCounts"))))))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "clause")) (EBlock (DoLet false false (PVar "params") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "take") (EVar "nMethodDicts")) (EVar "pats")) (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "receiver")) (EVar "unplaced")) (EVar "noBinderId")))) (EApp (EVar "fst") (EVar "clause")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "shape")) (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "mname")) (EApp (EVar "tyvarsInArgs") (EFieldAccess (EVar "shape") "isTys"))) (EApp (EApp (EApp (EApp (EVar "declaredArityOr") (EFieldAccess (EVar "facts") "implArities")) (EVar "ifaceWord")) (EVar "mname")) (EVar "params"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "ifaceWord")) (EApp (EApp (EVar "optionOr") (EVar "noneHeadTag")) (EApp (EVar "headTyconHead") (EFieldAccess (EVar "shape") "isTys")))) (EFieldAccess (EVar "shape") "isWord")) (EVar "noImplSym")) (EVar "positions")) (EVar "params")) (EApp (EApp (EVar "specializeRow") (EApp (EVar "spec") (EVar "shape"))) (EApp (EVar "snd") (EVar "clause"))))))) (EVar "heirs")))))) (EVar "clauses"))))))))
(DTypeSig false "orDefaultParams" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "orDefaultParams" ((PVar "facts") (PVar "rawPats") (PVar "body")) (EBlock (DoLet false false (PVar "pats") (EApp (EApp (EMethodRef "map") (EVar "eraseBytePat")) (EVar "rawPats"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "patHasOr")) (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "orTested") (EVar "facts")) (EVar "pats")) (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body"))) (EListLit)) (ETuple (EVar "pats") (EApp (EApp (EVar "lower") (EVar "facts")) (EVar "body")))))))
(DTypeSig false "orTested" (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))))
(DFunDef false "orTested" ((PVar "facts") (PVar "pats") (PVar "body") (PVar "tail")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "scrut") (PVar "pat")) (EApp (EVar "orParams") (EVar "pats"))) (DoExpr (ETuple (EVar "params") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "orDecision") (EVar "facts")) (EApp (EVar "NoArm") (EVar "noDeclLoc"))) (EVar "scrut")) (EVar "pat")) (EVar "body")) (EVar "tail"))))))
(DData Private "DefaultRow" () ((variant "DefaultRow" (ConNamed (field "drSelf" (TyCon "String")) (field "drReceiver" (TyCon "String")) (field "drIface" (TyCon "String")) (field "drWord" (TyCon "String")) (field "drSupers" (TyApp (TyCon "List") (TyCon "Route"))) (field "drReqs" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DTypeSig false "receiverFields" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Route"))))))
(DFunDef false "receiverFields" ((PVar "recv") (PVar "from") (PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "RProj") (EApp (EVar "RDict") (EVar "recv"))) (EListLit (EVar "i"))))) (EApp (EApp (EVar "range") (EVar "from")) (EBinOp "+" (EVar "from") (EVar "n")))))
(DTypeSig false "specializeRow" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "arity") (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "iface") (EFieldAccess (EVar "row") "drIface")) (EApp (EApp (EVar "isReceiverRoute") (EVar "row")) (EVar "route"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EApp (EApp (EApp (EVar "instanceRoute") (EFieldAccess (EVar "row") "drWord")) (EListLit)) (EFieldAccess (EVar "row") "drSupers"))) (EFieldAccess (EVar "row") "drReqs")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "methRoutes")))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "arity")) (EApp (EApp (EVar "renameReceiver") (EVar "row")) (EVar "route"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "implRoutes"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "methRoutes"))))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "renameReceiver") (EVar "row"))) (EVar "routes"))))
(DFunDef false "specializeRow" ((PVar "row") (PCon "CVar" (PVar "x") (PVar "addr"))) (EIf (EBinOp "==" (EVar "x") (EFieldAccess (EVar "row") "drSelf")) (EApp (EApp (EVar "CVar") (EFieldAccess (EVar "row") "drReceiver")) (EVar "addr")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr"))))
(DFunDef false "specializeRow" ((PVar "row") (PVar "e")) (EApp (EApp (EVar "mapChildren") (EApp (EVar "specializeRow") (EVar "row"))) (EVar "e")))
(DTypeSig false "isReceiverRoute" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "Route") (TyCon "Bool"))))
(DFunDef false "isReceiverRoute" ((PVar "row") (PCon "RDict" (PVar "d"))) (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")))
(DFunDef false "isReceiverRoute" ((PVar "row") (PCon "RDictFwd" (PVar "d"))) (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")))
(DFunDef false "isReceiverRoute" (PWild PWild) (EVar "False"))
(DTypeSig false "renameReceiver" (TyFun (TyCon "DefaultRow") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "renameReceiver" ((PVar "row")) (ELetGroup ((lgb "renamed" (clause ((PCon "RDict" (PVar "d"))) (EApp (EVar "RDict") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")) (EFieldAccess (EVar "row") "drReceiver") (EVar "d")))) (clause ((PCon "RDictFwd" (PVar "d"))) (EApp (EVar "RDictFwd") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "row") "drSelf")) (EFieldAccess (EVar "row") "drReceiver") (EVar "d")))) (clause ((PVar "route")) (EVar "route")))) (EApp (EVar "mapRoute") (EVar "renamed"))))
(DTypeSig false "lamParams" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "lamParams" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "lamParams") (EVar "e")))
(DFunDef false "lamParams" ((PCon "ELam" (PVar "ps") PWild)) (EVar "ps"))
(DFunDef false "lamParams" (PWild) (EListLit))
(DTypeSig false "underLam" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "underLam" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "underLam") (EVar "e")))
(DFunDef false "underLam" ((PCon "ELam" PWild (PVar "b"))) (EVar "b"))
(DFunDef false "underLam" ((PVar "e")) (EVar "e"))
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
