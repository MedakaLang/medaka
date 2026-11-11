# META
source_lines=451
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Pat(..)}
import ir.core_ir.{
  CArm(..),
  CBind(..),
  CClause(..),
  CExpr(..),
  CProgram(..),
  CStmt(..),
  CTree(..),
  leadingDictParams,
}
import ir.core_walk.{
  bindPats,
  foldExpr,
  renameBinders,
  rewriteExpr,
  rewriteExprScoped,
  rewriteProgramScoped,
}
import ir.core_opt_unfold.{varNames}
import ir.constructor_facts.{declaredCtorArity, planConstructors}
import ir.core_opt_simplify.{SimplifyFacts(..), simpleComponent, simplifyExpr}
import list.{last, zipWith}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omLookup
}
import support.symbol_encoding.{encodePair}
import support.util.{fallthroughName}
import types.runtime_types.{
  BinderRow(..),
  BinderTypeTable,
  RuntimeType(..),
  binderRowIn,
}
-- Core IR inlining of small functions: a saturated call of a small top-level
-- function becomes a block that binds each argument, in order, and then runs the
-- function's body, as GHC's simplifier inlines an unfolding at a call site.
--
-- A callee has one clause, at least one parameter, every parameter a variable and
-- none a dictionary, is not marked `@noinline`, does not name itself, and has a
-- body of at most `inlineBudget` nodes.  A call is inlined only where
-- `profitable` says so, and the block it becomes is simplified on the spot.
--
-- Each argument is bound by a `let` that takes the callee parameter's binder id,
-- so it keeps the parameter's representation, and every binder the body brings is
-- renamed to a name no other site uses.  So an argument is evaluated exactly
-- once, before the body, in order, and no name changes what it refers to:
-- `renameCapturingLocals` runs first, but it renames only a local binder that
-- spells a top-level binding, an impl method or a name an unfolding head reads,
-- so a local may still spell an extern no unfolding forwards to.  A call whose
-- callee reads a name a binder at the site rebinds is therefore left alone.
--
-- A call that is the scrutinee of a decision is inlined when the constructor the
-- body builds is then selected by `simplify`, not allocated.
--
-- A guard chain that fails reads the fall-through sentinel, which resumes the
-- enclosing function's next clause; at a call site that is the caller's.  So a
-- callee's `| otherwise` arms are taken as decided, and a body that can still
-- fall through is not inlined.

-- The node budget of an inlined body.
export
inlineBudget : Int
inlineBudget = 48

-- How many inlinings may nest inside one inlined body.
export
inlineDepth : Int
inlineDepth = 6

-- How many inlinings one call site outside every inlined body may open in all,
-- so a chain of small functions that each call the next several times cannot
-- grow the program exponentially.
export
inlineSiteBudget : Int
inlineSiteBudget = 64

-- A function the pass may inline: its body with the `| otherwise` arms decided
-- (`skipOtherwise`).  [free] holds the names the body reads that its own binders
-- do not bind, parameters excepted; [branches] and [fallsThrough] say whether
-- the body has an `if` and reads the fall-through sentinel.
data Callee = Callee {
  ceParams : List Pat,
  ceBody : CExpr,
  ceFree : List String,
  ceSigned : Option RuntimeType,
  ceBranches : Bool,
  ceFallsThrough : Bool,
}

-- What the pass reads at every site.  [fresh] numbers the inlinings, so each
-- one's binders get their own suffix.
data Inliner = Inliner {
  inCallees : OrdMap Callee,
  inFacts : SimplifyFacts,
  inFresh : Ref Int,
}

-- Inline the profitable calls of [prog].  [noInline] names the top-level
-- functions a `@noinline` attribute marks; [table] is the binder table of the
-- program's facts (`pfBinders`).
export
inlineSmallCalls : List String -> Option BinderTypeTable -> CProgram -> CProgram
inlineSmallCalls noInline table prog =
  let inliner = Inliner {
    inCallees = calleeTable noInline table prog,
    inFacts = SimplifyFacts table (planConstructors prog),
    inFresh = Ref 0,
  }
  rewriteProgramScoped (visit inliner 0 (Ref 0)) prog

-- ── profitability ─────────────────────────────────────────────────────────

-- Where a call sits: taken apart by a tuple `let` of that size, the scrutinee of a
-- decision on these arms and tree, or anywhere else.
data Site = SiteTuple Int | SiteScrutinee (List CArm) CTree | SitePlain

-- Whether a call of [callee] on [args] pays for its body, at parity with the LLVM
-- emitter's own inlining.  [site] says where the call sits.
-- - P1: the callee is declared with a `U32` or `I32` result, which then stays in
--   a register;
-- - P2: the call is taken apart by a tuple `let` and the body builds a tuple of
--   that size, so `simplify` binds the components without building the tuple;
-- - P3: the body branches, and a literal argument lets `simplifyExpr` decide
--   every branch, as a guard refusing a negative literal amount does;
-- - P4: the call is the scrutinee of a decision and `simplify` then selects the
--   arm, so the constructor the body builds is never allocated.
profitable : SimplifyFacts -> Site -> Callee -> List CExpr -> Bool
profitable facts site callee args =
  returnsRaw32 callee
    || isTupleSite site callee
    || settledByLiterals facts callee args
    || settlesDecision facts site callee args

isTupleSite : Site -> Callee -> Bool
isTupleSite (SiteTuple n) callee = tupleArity callee.ceBody == Some n
isTupleSite _ _ = False

-- The decision the call scrutinizes no longer tests it once the body is bound to
-- the arguments and simplified.  The trial is run only for a body that branches
-- or is itself a constructor, the two shapes that can hand a constructor over.
settlesDecision : SimplifyFacts -> Site -> Callee -> List CExpr -> Bool
settlesDecision facts (SiteScrutinee arms tree) callee args =
  (callee.ceBranches || buildsConstructor facts callee.ceBody)
    && (match simplifyExpr facts (CDecision (trialBlock callee args) arms tree)
      CDecision _ arms2 _ => length arms2 /= length arms
      _ => True)
settlesDecision _ _ _ _ = False

buildsConstructor : SimplifyFacts -> CExpr -> Bool
buildsConstructor facts (CVar c _) = isSome (declaredCtorArity facts.ctors c)
buildsConstructor facts (CApp (CVar c _) _ _) =
  isSome (declaredCtorArity facts.ctors c)
buildsConstructor _ _ = False

returnsRaw32 : Callee -> Bool
returnsRaw32 callee = match callee.ceSigned
  Some RTU32 => True
  Some RTI32 => True
  _ => False

-- The size of the tuple a body ends in.
tupleArity : CExpr -> Option Int
tupleArity (CTuple es) = Some (length es)
tupleArity (CBlock stmts) = match last stmts
  Some (CSExpr (CTuple es)) => Some (length es)
  _ => None
tupleArity _ = None

-- The callee's body, bound to [args], has no `if` left once simplified.  The trial
-- block is examined only, so its binders take one fixed suffix.
settledByLiterals : SimplifyFacts -> Callee -> List CExpr -> Bool
settledByLiterals facts callee args =
  callee.ceBranches
    && any isLiteral args
    && not (hasIf (simplifyExpr facts (trialBlock callee args)))

trialBlock : Callee -> List CExpr -> CExpr
trialBlock callee args =
  let (params, body) = expansion "$inl" callee
  callBlock params args body

isLiteral : CExpr -> Bool
isLiteral (CLit _) = True
isLiteral _ = False

hasIf : CExpr -> Bool
hasIf e = foldExpr (acc n => acc || isIf n) False e

isIf : CExpr -> Bool
isIf (CIf _ _ _) = True
isIf _ = False

-- ── sites ─────────────────────────────────────────────────────────────────

-- One node of the walk at nesting [depth]; [spent] counts the inlinings the
-- enclosing outermost site has opened.
visit : Inliner -> Int -> Ref Int -> OrdMap Unit -> CExpr -> CExpr
visit inliner depth spent scope (e@(CApp (CVar f _) args _)) =
  optionOr e (inlineAt inliner depth spent scope SitePlain f args)
visit inliner depth spent scope (e@(CBlock stmts)) =
  if any destructuresCall stmts then
    CBlock (destructuredStmts inliner depth spent scope stmts)
  else
    e
visit inliner depth spent scope (CLet False pat rhs body) =
  CLet False pat (destructured inliner depth spent scope pat rhs) body
visit inliner depth spent scope (e@(CDecision (CApp (CVar f _) args _) arms tree)) =
  match inlineAt inliner depth spent scope (SiteScrutinee arms tree) f args
    Some block => CDecision block arms tree
    None => e
visit _ _ _ _ e = e

-- The statements of a block with each tuple `let` of a call inlined where that
-- pays; each statement sees the binders of the ones before it.
destructuredStmts : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  List CStmt ->
  List CStmt
destructuredStmts inliner depth spent = go
  where
    go _ [] = []
    go s ((CSLet False pat rhs) :: rest) =
      CSLet False pat (destructured inliner depth spent s pat rhs)
        :: go (bindPats [pat] s) rest
    go s ((stmt@(CSLet True pat _)) :: rest) =
      stmt :: go (bindPats [pat] s) rest
    go s (stmt :: rest) = stmt :: go s rest

-- A statement `destructured` may rewrite.
destructuresCall : CStmt -> Bool
destructuresCall (CSLet False (PTuple _) (CApp (CVar _ _) _ _)) = True
destructuresCall _ = False

-- [rhs] of a non-recursive `let` of [pat], inlined when it is a call that a tuple
-- of variables and wildcards takes apart.
destructured : Inliner -> Int -> Ref Int -> OrdMap Unit -> Pat -> CExpr -> CExpr
destructured inliner depth spent scope (PTuple pats) (rhs@(CApp (CVar f _) args _))
  | all simpleComponent pats =
    optionOr
      rhs
      (inlineAt inliner depth spent scope (SiteTuple (length pats)) f args)
destructured _ _ _ _ _ rhs = rhs

-- The block a call of [f] on [args] becomes, when [f] is a callee no binder in
-- [scope] rebinds, the call is saturated, the callee reads no name [scope]
-- rebinds, there is room for another inlining, and the call pays.  The body's own
-- calls are inlined one level deeper, against the enclosing site's budget.
inlineAt : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Site ->
  String ->
  List CExpr ->
  Option CExpr
inlineAt inliner depth spent scope site f args = do
  callee <- if omHasKey f scope || not (hasRoom depth spent) then
    None
  else
    omLookup f inliner.inCallees
  if length callee.ceParams == length args
    && not (any (x => omHasKey x scope) callee.ceFree)
    && profitable inliner.inFacts site callee args
    && not (fallsThrough inliner.inFacts callee args) then
    Some (expand inliner depth spent scope callee args)
  else
    None

-- An outermost site always has room; a nested one while it is less than
-- `inlineDepth` deep and its site has opened fewer than `inlineSiteBudget`.
hasRoom : Int -> Ref Int -> Bool
hasRoom depth spent =
  depth == 0 || depth < inlineDepth && !spent < inlineSiteBudget

expand : Inliner ->
  Int ->
  Ref Int ->
  OrdMap Unit ->
  Callee ->
  List CExpr ->
  CExpr
expand inliner depth spent scope callee args =
  let budget = if depth == 0 then Ref 0 else spent
  budget := !budget + 1
  let n = !inliner.inFresh
  inliner.inFresh := n + 1
  let (params, body) = expansion "$inl\{intToString n}" callee
  let inner = bindPats params scope
  settle
    inliner.inFacts
    (callBlock
      params
      args
      (rewriteExprScoped (visit inliner (depth + 1) budget) inner body))

-- [block] simplified, and a block left holding one expression replaced by it.
-- The LLVM emitter keeps a raw `U32`, `I32` or `U64` value in a register through
-- operators and branches, but computes a block's value as a word, which boxes a
-- `U64`.
settle : SimplifyFacts -> CExpr -> CExpr
settle facts block = match simplifyExpr facts block
  CBlock [CSExpr only] => only
  other => other

-- The callee's parameters and body with every binder suffixed by [suffix].
expansion : String -> Callee -> (List Pat, CExpr)
expansion suffix callee =
  match (renameBinders
    (x => Some "\{x}\{suffix}")
    (CLam callee.ceParams callee.ceBody))
    CLam params body => (params, body)
    _ => panic "inline: renaming a lambda gave another node (internal error)"

-- The block a call becomes: one `let` per argument, in order, then the body.
callBlock : List Pat -> List CExpr -> CExpr -> CExpr
callBlock params args body =
  CBlock (zipWith (CSLet False) params args ++ statements body)

statements : CExpr -> List CStmt
statements (CBlock stmts) = stmts
statements e = [CSExpr e]

-- The inlined block could read the fall-through sentinel: the callee's body
-- reads it, and its arguments do not decide every branch that leads there.
fallsThrough : SimplifyFacts -> Callee -> List CExpr -> Bool
fallsThrough facts callee args =
  callee.ceFallsThrough
    && readsFallthrough (simplifyExpr facts (trialBlock callee args))

readsFallthrough : CExpr -> Bool
readsFallthrough e = foldExpr (acc n => acc || isFallthrough n) False e

isFallthrough : CExpr -> Bool
isFallthrough (CVar x _) = x == fallthroughName
isFallthrough _ = False

-- [e] with each guard arm `if otherwise then a else b` replaced by `a`.
-- `otherwise` is the prelude's `True`, and a callee body reads it as the
-- top-level name, since `renameCapturingLocals` ran first, so the test always
-- holds.
skipOtherwise : CExpr -> CExpr
skipOtherwise e = rewriteExpr dropOtherwise e

dropOtherwise : CExpr -> CExpr
dropOtherwise (CIf (CVar o _) taken _)
  | o == coreOtherwise = taken
dropOtherwise e = e

coreOtherwise : String
coreOtherwise = encodePair "core" "otherwise"

-- ── the callee table ──────────────────────────────────────────────────────

calleeTable : List String -> Option BinderTypeTable -> CProgram -> OrdMap Callee
calleeTable noInline table (CProgram binds _ _ _ _ _) =
  let excluded = omFromNames noInline omEmpty
  fold (acc b => calleeRow excluded table b acc) omEmpty binds

calleeRow : OrdMap Unit ->
  Option BinderTypeTable ->
  CBind ->
  OrdMap Callee ->
  OrdMap Callee
calleeRow excluded table (CBind name [CClause pats body] _ bid) acc
  | not (omHasKey name excluded)
    && leadingDictParams pats == 0 = match varNames pats
    Some (params@(_ :: _)) if coreSize body <= inlineBudget =>
      let guarded = skipOtherwise body
      let free = freeNames params guarded
      if elem name free then
        acc
      else
        omInsert
          name
          Callee {
            ceParams = pats,
            ceBody = guarded,
            ceFree = free,
            ceSigned = signedReturn (binderRowIn table bid),
            ceBranches = hasIf guarded,
            ceFallsThrough = readsFallthrough guarded,
          }
          acc
    _ => acc
calleeRow _ _ _ acc = acc

-- What a function declared with a type signature returns.
signedReturn : Option BinderRow -> Option RuntimeType
signedReturn (Some row) = if row.brSigned then row.brReturns else None
signedReturn None = None

-- The names [body] reads that no binder of its own binds, [params] excepted.  A
-- method or constrained-function occurrence reads its name too.
freeNames : List String -> CExpr -> List String
freeNames params body =
  let seen = Ref []
  let _ = rewriteExprScoped (noteFree seen) (omFromNames params omEmpty) body
  !seen

noteFree : Ref (List String) -> OrdMap Unit -> CExpr -> CExpr
noteFree seen scope e = match readName e
  Some x if not (omHasKey x scope) =>
    seen := x :: !seen
    e
  _ => e

readName : CExpr -> Option String
readName (CVar x _) = Some x
readName (CMethod x _) = Some x
readName (CDict x _) = Some x
readName _ = None

-- The number of Core IR nodes in an expression, counted up to one past the
-- budget.  A node of any shape `coreChildren` does not list (a match, a lambda,
-- a record) counts as over the budget, so its function is never inlined.
export
coreSize : CExpr -> Int
coreSize ex = coreSizeGo [ex] 0

coreSizeGo : List CExpr -> Int -> Int
coreSizeGo [] n = n
coreSizeGo (x :: rest) n =
  if n > inlineBudget then
    n
  else match coreChildren x
    Some kids => coreSizeGo (kids ++ rest) (n + 1)
    None => inlineBudget + 1

coreChildren : CExpr -> Option (List CExpr)
coreChildren (CLit _) = Some []
coreChildren (CVar _ _) = Some []
coreChildren (CApp f args _) = Some (f :: args)
coreChildren (CBinPrim _ l r _ _) = Some [l, r]
coreChildren (CUnOp _ x _) = Some [x]
coreChildren (CIf c t f) = Some [c, t, f]
coreChildren (CLet _ _ e1 e2) = Some [e1, e2]
coreChildren (CBlock stmts) = Some (stmtExprs stmts)
coreChildren (CTuple es) = Some es
coreChildren (CMethod _ _) = Some []
coreChildren (CDict _ _) = Some []
coreChildren (CStatic e) = Some [e]
coreChildren _ = None

stmtExprs : List CStmt -> List CExpr
stmtExprs [] = []
stmtExprs ((CSExpr x) :: rest) = x :: stmtExprs rest
stmtExprs ((CSLet _ _ x) :: rest) = x :: stmtExprs rest
stmtExprs ((CSAssign _ x) :: rest) = x :: stmtExprs rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CTree" true) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindPats" false) (mem "foldExpr" false) (mem "renameBinders" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "varNames" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "SimplifyFacts" true) (mem "simpleComponent" false) (mem "simplifyExpr" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "RuntimeType" true) (mem "binderRowIn" false))))
(DTypeSig true "inlineBudget" (TyCon "Int"))
(DFunDef false "inlineBudget" () (ELit (LInt 48)))
(DTypeSig true "inlineDepth" (TyCon "Int"))
(DFunDef false "inlineDepth" () (ELit (LInt 6)))
(DTypeSig true "inlineSiteBudget" (TyCon "Int"))
(DFunDef false "inlineSiteBudget" () (ELit (LInt 64)))
(DData Private "Callee" () ((variant "Callee" (ConNamed (field "ceParams" (TyApp (TyCon "List") (TyCon "Pat"))) (field "ceBody" (TyCon "CExpr")) (field "ceFree" (TyApp (TyCon "List") (TyCon "String"))) (field "ceSigned" (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (field "ceBranches" (TyCon "Bool")) (field "ceFallsThrough" (TyCon "Bool"))))) ())
(DData Private "Inliner" () ((variant "Inliner" (ConNamed (field "inCallees" (TyApp (TyCon "OrdMap") (TyCon "Callee"))) (field "inFacts" (TyCon "SimplifyFacts")) (field "inFresh" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig true "inlineSmallCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "inlineSmallCalls" ((PVar "noInline") (PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "inliner") (ERecordCreate "Inliner" ((fa "inCallees" (EApp (EApp (EApp (EVar "calleeTable") (EVar "noInline")) (EVar "table")) (EVar "prog"))) (fa "inFacts" (EApp (EApp (EVar "SimplifyFacts") (EVar "table")) (EApp (EVar "planConstructors") (EVar "prog")))) (fa "inFresh" (EApp (EVar "Ref") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EApp (EVar "visit") (EVar "inliner")) (ELit (LInt 0))) (EApp (EVar "Ref") (ELit (LInt 0))))) (EVar "prog")))))
(DData Private "Site" () ((variant "SiteTuple" (ConPos (TyCon "Int"))) (variant "SiteScrutinee" (ConPos (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))) (variant "SitePlain" (ConPos))) ())
(DTypeSig false "profitable" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "profitable" ((PVar "facts") (PVar "site") (PVar "callee") (PVar "args")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "returnsRaw32") (EVar "callee")) (EApp (EApp (EVar "isTupleSite") (EVar "site")) (EVar "callee"))) (EApp (EApp (EApp (EVar "settledByLiterals") (EVar "facts")) (EVar "callee")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "settlesDecision") (EVar "facts")) (EVar "site")) (EVar "callee")) (EVar "args"))))
(DTypeSig false "isTupleSite" (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyCon "Bool"))))
(DFunDef false "isTupleSite" ((PCon "SiteTuple" (PVar "n")) (PVar "callee")) (EBinOp "==" (EApp (EVar "tupleArity") (EFieldAccess (EVar "callee") "ceBody")) (EApp (EVar "Some") (EVar "n"))))
(DFunDef false "isTupleSite" (PWild PWild) (EVar "False"))
(DTypeSig false "settlesDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "settlesDecision" ((PVar "facts") (PCon "SiteScrutinee" (PVar "arms") (PVar "tree")) (PVar "callee") (PVar "args")) (EBinOp "&&" (EBinOp "||" (EFieldAccess (EVar "callee") "ceBranches") (EApp (EApp (EVar "buildsConstructor") (EVar "facts")) (EFieldAccess (EVar "callee") "ceBody"))) (EMatch (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))) (EVar "arms")) (EVar "tree"))) (arm (PCon "CDecision" PWild (PVar "arms2") PWild) () (EBinOp "/=" (EApp (EVar "length") (EVar "arms2")) (EApp (EVar "length") (EVar "arms")))) (arm PWild () (EVar "True")))))
(DFunDef false "settlesDecision" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "buildsConstructor" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "buildsConstructor" ((PVar "facts") (PCon "CVar" (PVar "c") PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c"))))
(DFunDef false "buildsConstructor" ((PVar "facts") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) PWild PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c"))))
(DFunDef false "buildsConstructor" (PWild PWild) (EVar "False"))
(DTypeSig false "returnsRaw32" (TyFun (TyCon "Callee") (TyCon "Bool")))
(DFunDef false "returnsRaw32" ((PVar "callee")) (EMatch (EFieldAccess (EVar "callee") "ceSigned") (arm (PCon "Some" (PCon "RTU32")) () (EVar "True")) (arm (PCon "Some" (PCon "RTI32")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "tupleArity" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "tupleArity" ((PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EApp (EVar "length") (EVar "es"))))
(DFunDef false "tupleArity" ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "CSExpr" (PCon "CTuple" (PVar "es")))) () (EApp (EVar "Some") (EApp (EVar "length") (EVar "es")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleArity" (PWild) (EVar "None"))
(DTypeSig false "settledByLiterals" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "settledByLiterals" ((PVar "facts") (PVar "callee") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "callee") "ceBranches") (EApp (EApp (EVar "any") (EVar "isLiteral")) (EVar "args"))) (EApp (EVar "not") (EApp (EVar "hasIf") (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args")))))))
(DTypeSig false "trialBlock" (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "trialBlock" ((PVar "callee") (PVar "args")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EApp (EVar "expansion") (ELit (LString "$inl"))) (EVar "callee"))) (DoExpr (EApp (EApp (EApp (EVar "callBlock") (EVar "params")) (EVar "args")) (EVar "body")))))
(DTypeSig false "isLiteral" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLiteral" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isLiteral" (PWild) (EVar "False"))
(DTypeSig false "hasIf" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "hasIf" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isIf") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isIf" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isIf" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isIf" (PWild) (EVar "False"))
(DTypeSig false "visit" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "SitePlain")) (EVar "f")) (EVar "args"))))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EVar "any") (EVar "destructuresCall")) (EVar "stmts")) (EApp (EVar "CBlock") (EApp (EApp (EApp (EApp (EApp (EVar "destructuredStmts") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "stmts"))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "CLet" (PCon "False") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "destructured") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "pat")) (EVar "rhs"))) (EVar "body")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) (PVar "arms") (PVar "tree")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "SiteScrutinee") (EVar "arms")) (EVar "tree"))) (EVar "f")) (EVar "args")) (arm (PCon "Some" (PVar "block")) () (EApp (EApp (EApp (EVar "CDecision") (EVar "block")) (EVar "arms")) (EVar "tree"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "visit" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "destructuredStmts" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))))
(DFunDef false "destructuredStmts" ((PVar "inliner") (PVar "depth") (PVar "spent")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "s") (PCons (PCon "CSLet" (PCon "False") (PVar "pat") (PVar "rhs")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "destructured") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "s")) (EVar "pat")) (EVar "rhs"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "rest")))) (clause ((PVar "s") (PCons (PAs "stmt" (PCon "CSLet" (PCon "True") (PVar "pat") PWild)) (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "rest")))) (clause ((PVar "s") (PCons (PVar "stmt") (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EApp (EVar "go") (EVar "s")) (EVar "rest")))))) (EVar "go")))
(DTypeSig false "destructuresCall" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "destructuresCall" ((PCon "CSLet" (PCon "False") (PCon "PTuple" PWild) (PCon "CApp" (PCon "CVar" PWild PWild) PWild PWild))) (EVar "True"))
(DFunDef false "destructuresCall" (PWild) (EVar "False"))
(DTypeSig false "destructured" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "destructured" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "PTuple" (PVar "pats")) (PAs "rhs" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild))) (EIf (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats")) (EApp (EApp (EVar "optionOr") (EVar "rhs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EVar "SiteTuple") (EApp (EVar "length") (EVar "pats")))) (EVar "f")) (EVar "args"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "destructured" (PWild PWild PWild PWild PWild (PVar "rhs")) (EVar "rhs"))
(DTypeSig false "inlineAt" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "CExpr"))))))))))
(DFunDef false "inlineAt" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "site") (PVar "f") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EApp (EVar "not") (EApp (EApp (EVar "hasRoom") (EVar "depth")) (EVar "spent")))) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "inliner") "inCallees")))) (ELam ((PVar "callee")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EFieldAccess (EVar "callee") "ceParams")) (EApp (EVar "length") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EFieldAccess (EVar "callee") "ceFree")))) (EApp (EApp (EApp (EApp (EVar "profitable") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "site")) (EVar "callee")) (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "fallsThrough") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "callee")) (EVar "args")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "expand") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "callee")) (EVar "args"))) (EVar "None")))))
(DTypeSig false "hasRoom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "hasRoom" ((PVar "depth") (PVar "spent")) (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "<" (EVar "depth") (EVar "inlineDepth")) (EBinOp "<" (EUnOp "!" (EVar "spent")) (EVar "inlineSiteBudget")))))
(DTypeSig false "expand" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))))))
(DFunDef false "expand" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "callee") (PVar "args")) (EBlock (DoLet false false (PVar "budget") (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Ref") (ELit (LInt 0))) (EVar "spent"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "budget")) (EBinOp "+" (EUnOp "!" (EVar "budget")) (ELit (LInt 1))))) (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "inliner") "inFresh"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EApp (EVar "expansion") (EBinOp "++" (EBinOp "++" (ELit (LString "$inl")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (EVar "callee"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EVar "params")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "settle") (EFieldAccess (EVar "inliner") "inFacts")) (EApp (EApp (EApp (EVar "callBlock") (EVar "params")) (EVar "args")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "visit") (EVar "inliner")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "budget"))) (EVar "inner")) (EVar "body")))))))
(DTypeSig false "settle" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "settle" ((PVar "facts") (PVar "block")) (EMatch (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "block")) (arm (PCon "CBlock" (PList (PCon "CSExpr" (PVar "only")))) () (EVar "only")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "expansion" (TyFun (TyCon "String") (TyFun (TyCon "Callee") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "expansion" ((PVar "suffix") (PVar "callee")) (EMatch (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString "")))))) (EApp (EApp (EVar "CLam") (EFieldAccess (EVar "callee") "ceParams")) (EFieldAccess (EVar "callee") "ceBody"))) (arm (PCon "CLam" (PVar "params") (PVar "body")) () (ETuple (EVar "params") (EVar "body"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "inline: renaming a lambda gave another node (internal error)"))))))
(DTypeSig false "callBlock" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "callBlock" ((PVar "params") (PVar "args") (PVar "body")) (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "params")) (EVar "args")) (EApp (EVar "statements") (EVar "body")))))
(DTypeSig false "statements" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CStmt"))))
(DFunDef false "statements" ((PCon "CBlock" (PVar "stmts"))) (EVar "stmts"))
(DFunDef false "statements" ((PVar "e")) (EListLit (EApp (EVar "CSExpr") (EVar "e"))))
(DTypeSig false "fallsThrough" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "fallsThrough" ((PVar "facts") (PVar "callee") (PVar "args")) (EBinOp "&&" (EFieldAccess (EVar "callee") "ceFallsThrough") (EApp (EVar "readsFallthrough") (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))))))
(DTypeSig false "readsFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "readsFallthrough" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isFallthrough") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isFallthrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "isFallthrough" (PWild) (EVar "False"))
(DTypeSig false "skipOtherwise" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "skipOtherwise" ((PVar "e")) (EApp (EApp (EVar "rewriteExpr") (EVar "dropOtherwise")) (EVar "e")))
(DTypeSig false "dropOtherwise" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "dropOtherwise" ((PCon "CIf" (PCon "CVar" (PVar "o") PWild) (PVar "taken") PWild)) (EIf (EBinOp "==" (EVar "o") (EVar "coreOtherwise")) (EVar "taken") (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "dropOtherwise" ((PVar "e")) (EVar "e"))
(DTypeSig false "coreOtherwise" (TyCon "String"))
(DFunDef false "coreOtherwise" () (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (ELit (LString "otherwise"))))
(DTypeSig false "calleeTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Callee"))))))
(DFunDef false "calleeTable" ((PVar "noInline") (PVar "table") (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "excluded") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "excluded")) (EVar "table")) (EVar "b")) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds")))))
(DTypeSig false "calleeRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CBind") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Callee")) (TyApp (TyCon "OrdMap") (TyCon "Callee")))))))
(DFunDef false "calleeRow" ((PVar "excluded") (PVar "table") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild (PVar "bid")) (PVar "acc")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded"))) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0)))) (EMatch (EApp (EVar "varNames") (EVar "pats")) (arm (PCon "Some" (PAs "params" (PCons PWild PWild))) ((GBool (EBinOp "<=" (EApp (EVar "coreSize") (EVar "body")) (EVar "inlineBudget")))) (EBlock (DoLet false false (PVar "guarded") (EApp (EVar "skipOtherwise") (EVar "body"))) (DoLet false false (PVar "free") (EApp (EApp (EVar "freeNames") (EVar "params")) (EVar "guarded"))) (DoExpr (EIf (EApp (EApp (EVar "elem") (EVar "name")) (EVar "free")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ERecordCreate "Callee" ((fa "ceParams" (EVar "pats")) (fa "ceBody" (EVar "guarded")) (fa "ceFree" (EVar "free")) (fa "ceSigned" (EApp (EVar "signedReturn") (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")))) (fa "ceBranches" (EApp (EVar "hasIf") (EVar "guarded"))) (fa "ceFallsThrough" (EApp (EVar "readsFallthrough") (EVar "guarded")))))) (EVar "acc")))))) (arm PWild () (EVar "acc"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "calleeRow" (PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "signedReturn" (TyFun (TyApp (TyCon "Option") (TyCon "BinderRow")) (TyApp (TyCon "Option") (TyCon "RuntimeType"))))
(DFunDef false "signedReturn" ((PCon "Some" (PVar "row"))) (EIf (EFieldAccess (EVar "row") "brSigned") (EFieldAccess (EVar "row") "brReturns") (EVar "None")))
(DFunDef false "signedReturn" ((PCon "None")) (EVar "None"))
(DTypeSig false "freeNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeNames" ((PVar "params") (PVar "body")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "noteFree") (EVar "seen"))) (EApp (EApp (EVar "omFromNames") (EVar "params")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "seen")))))
(DTypeSig false "noteFree" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "noteFree" ((PVar "seen") (PVar "scope") (PVar "e")) (EMatch (EApp (EVar "readName") (EVar "e")) (arm (PCon "Some" (PVar "x")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "e")))) (arm PWild () (EVar "e"))))
(DTypeSig false "readName" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "readName" ((PCon "CVar" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" ((PCon "CMethod" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" ((PCon "CDict" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" (PWild) (EVar "None"))
(DTypeSig true "coreSize" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "coreSize" ((PVar "ex")) (EApp (EApp (EVar "coreSizeGo") (EListLit (EVar "ex"))) (ELit (LInt 0))))
(DTypeSig false "coreSizeGo" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "coreSizeGo" ((PList) (PVar "n")) (EVar "n"))
(DFunDef false "coreSizeGo" ((PCons (PVar "x") (PVar "rest")) (PVar "n")) (EIf (EBinOp ">" (EVar "n") (EVar "inlineBudget")) (EVar "n") (EMatch (EApp (EVar "coreChildren") (EVar "x")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EVar "coreSizeGo") (EBinOp "++" (EVar "kids") (EVar "rest"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (arm (PCon "None") () (EBinOp "+" (EVar "inlineBudget") (ELit (LInt 1)))))))
(DTypeSig false "coreChildren" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "coreChildren" ((PCon "CLit" PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CVar" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EApp (EVar "Some") (EBinOp "::" (EVar "f") (EVar "args"))))
(DFunDef false "coreChildren" ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "l") (EVar "r"))))
(DFunDef false "coreChildren" ((PCon "CUnOp" PWild (PVar "x") PWild)) (EApp (EVar "Some") (EListLit (EVar "x"))))
(DFunDef false "coreChildren" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EVar "Some") (EListLit (EVar "c") (EVar "t") (EVar "f"))))
(DFunDef false "coreChildren" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EApp (EVar "Some") (EListLit (EVar "e1") (EVar "e2"))))
(DFunDef false "coreChildren" ((PCon "CBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EVar "stmtExprs") (EVar "stmts"))))
(DFunDef false "coreChildren" ((PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "coreChildren" ((PCon "CMethod" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CDict" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "Some") (EListLit (EVar "e"))))
(DFunDef false "coreChildren" (PWild) (EVar "None"))
(DTypeSig false "stmtExprs" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "stmtExprs" ((PList)) (EListLit))
(DFunDef false "stmtExprs" ((PCons (PCon "CSExpr" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
(DFunDef false "stmtExprs" ((PCons (PCon "CSLet" PWild PWild (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
(DFunDef false "stmtExprs" ((PCons (PCon "CSAssign" PWild (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "CStmt" true) (mem "CTree" true) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindPats" false) (mem "foldExpr" false) (mem "renameBinders" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false) (mem "rewriteProgramScoped" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "varNames" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "declaredCtorArity" false) (mem "planConstructors" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "SimplifyFacts" true) (mem "simpleComponent" false) (mem "simplifyExpr" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "BinderTypeTable" false) (mem "RuntimeType" true) (mem "binderRowIn" false))))
(DTypeSig true "inlineBudget" (TyCon "Int"))
(DFunDef false "inlineBudget" () (ELit (LInt 48)))
(DTypeSig true "inlineDepth" (TyCon "Int"))
(DFunDef false "inlineDepth" () (ELit (LInt 6)))
(DTypeSig true "inlineSiteBudget" (TyCon "Int"))
(DFunDef false "inlineSiteBudget" () (ELit (LInt 64)))
(DData Private "Callee" () ((variant "Callee" (ConNamed (field "ceParams" (TyApp (TyCon "List") (TyCon "Pat"))) (field "ceBody" (TyCon "CExpr")) (field "ceFree" (TyApp (TyCon "List") (TyCon "String"))) (field "ceSigned" (TyApp (TyCon "Option") (TyCon "RuntimeType"))) (field "ceBranches" (TyCon "Bool")) (field "ceFallsThrough" (TyCon "Bool"))))) ())
(DData Private "Inliner" () ((variant "Inliner" (ConNamed (field "inCallees" (TyApp (TyCon "OrdMap") (TyCon "Callee"))) (field "inFacts" (TyCon "SimplifyFacts")) (field "inFresh" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig true "inlineSmallCalls" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "inlineSmallCalls" ((PVar "noInline") (PVar "table") (PVar "prog")) (EBlock (DoLet false false (PVar "inliner") (ERecordCreate "Inliner" ((fa "inCallees" (EApp (EApp (EApp (EVar "calleeTable") (EVar "noInline")) (EVar "table")) (EVar "prog"))) (fa "inFacts" (EApp (EApp (EVar "SimplifyFacts") (EVar "table")) (EApp (EVar "planConstructors") (EVar "prog")))) (fa "inFresh" (EApp (EVar "Ref") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EVar "rewriteProgramScoped") (EApp (EApp (EApp (EVar "visit") (EVar "inliner")) (ELit (LInt 0))) (EApp (EVar "Ref") (ELit (LInt 0))))) (EVar "prog")))))
(DData Private "Site" () ((variant "SiteTuple" (ConPos (TyCon "Int"))) (variant "SiteScrutinee" (ConPos (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))) (variant "SitePlain" (ConPos))) ())
(DTypeSig false "profitable" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "profitable" ((PVar "facts") (PVar "site") (PVar "callee") (PVar "args")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "returnsRaw32") (EVar "callee")) (EApp (EApp (EVar "isTupleSite") (EVar "site")) (EVar "callee"))) (EApp (EApp (EApp (EVar "settledByLiterals") (EVar "facts")) (EVar "callee")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "settlesDecision") (EVar "facts")) (EVar "site")) (EVar "callee")) (EVar "args"))))
(DTypeSig false "isTupleSite" (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyCon "Bool"))))
(DFunDef false "isTupleSite" ((PCon "SiteTuple" (PVar "n")) (PVar "callee")) (EBinOp "==" (EApp (EVar "tupleArity") (EFieldAccess (EVar "callee") "ceBody")) (EApp (EVar "Some") (EVar "n"))))
(DFunDef false "isTupleSite" (PWild PWild) (EVar "False"))
(DTypeSig false "settlesDecision" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Site") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool"))))))
(DFunDef false "settlesDecision" ((PVar "facts") (PCon "SiteScrutinee" (PVar "arms") (PVar "tree")) (PVar "callee") (PVar "args")) (EBinOp "&&" (EBinOp "||" (EFieldAccess (EVar "callee") "ceBranches") (EApp (EApp (EVar "buildsConstructor") (EVar "facts")) (EFieldAccess (EVar "callee") "ceBody"))) (EMatch (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))) (EVar "arms")) (EVar "tree"))) (arm (PCon "CDecision" PWild (PVar "arms2") PWild) () (EBinOp "/=" (EApp (EMethodRef "length") (EVar "arms2")) (EApp (EMethodRef "length") (EVar "arms")))) (arm PWild () (EVar "True")))))
(DFunDef false "settlesDecision" (PWild PWild PWild PWild) (EVar "False"))
(DTypeSig false "buildsConstructor" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "buildsConstructor" ((PVar "facts") (PCon "CVar" (PVar "c") PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c"))))
(DFunDef false "buildsConstructor" ((PVar "facts") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) PWild PWild)) (EApp (EVar "isSome") (EApp (EApp (EVar "declaredCtorArity") (EFieldAccess (EVar "facts") "ctors")) (EVar "c"))))
(DFunDef false "buildsConstructor" (PWild PWild) (EVar "False"))
(DTypeSig false "returnsRaw32" (TyFun (TyCon "Callee") (TyCon "Bool")))
(DFunDef false "returnsRaw32" ((PVar "callee")) (EMatch (EFieldAccess (EVar "callee") "ceSigned") (arm (PCon "Some" (PCon "RTU32")) () (EVar "True")) (arm (PCon "Some" (PCon "RTI32")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "tupleArity" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "tupleArity" ((PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "es"))))
(DFunDef false "tupleArity" ((PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "CSExpr" (PCon "CTuple" (PVar "es")))) () (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "es")))) (arm PWild () (EVar "None"))))
(DFunDef false "tupleArity" (PWild) (EVar "None"))
(DTypeSig false "settledByLiterals" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "settledByLiterals" ((PVar "facts") (PVar "callee") (PVar "args")) (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "callee") "ceBranches") (EApp (EApp (EDictApp "any") (EVar "isLiteral")) (EVar "args"))) (EApp (EVar "not") (EApp (EVar "hasIf") (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args")))))))
(DTypeSig false "trialBlock" (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "trialBlock" ((PVar "callee") (PVar "args")) (EBlock (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EApp (EVar "expansion") (ELit (LString "$inl"))) (EVar "callee"))) (DoExpr (EApp (EApp (EApp (EVar "callBlock") (EVar "params")) (EVar "args")) (EVar "body")))))
(DTypeSig false "isLiteral" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLiteral" ((PCon "CLit" PWild)) (EVar "True"))
(DFunDef false "isLiteral" (PWild) (EVar "False"))
(DTypeSig false "hasIf" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "hasIf" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isIf") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isIf" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isIf" ((PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isIf" (PWild) (EVar "False"))
(DTypeSig false "visit" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "SitePlain")) (EVar "f")) (EVar "args"))))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CBlock" (PVar "stmts")))) (EIf (EApp (EApp (EDictApp "any") (EVar "destructuresCall")) (EVar "stmts")) (EApp (EVar "CBlock") (EApp (EApp (EApp (EApp (EApp (EVar "destructuredStmts") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "stmts"))) (EVar "e")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "CLet" (PCon "False") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "destructured") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "pat")) (EVar "rhs"))) (EVar "body")))
(DFunDef false "visit" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PAs "e" (PCon "CDecision" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild) (PVar "arms") (PVar "tree")))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EApp (EVar "SiteScrutinee") (EVar "arms")) (EVar "tree"))) (EVar "f")) (EVar "args")) (arm (PCon "Some" (PVar "block")) () (EApp (EApp (EApp (EVar "CDecision") (EVar "block")) (EVar "arms")) (EVar "tree"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "visit" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "destructuredStmts" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))))
(DFunDef false "destructuredStmts" ((PVar "inliner") (PVar "depth") (PVar "spent")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "s") (PCons (PCon "CSLet" (PCon "False") (PVar "pat") (PVar "rhs")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "destructured") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "s")) (EVar "pat")) (EVar "rhs"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "rest")))) (clause ((PVar "s") (PCons (PAs "stmt" (PCon "CSLet" (PCon "True") (PVar "pat") PWild)) (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EApp (EVar "go") (EApp (EApp (EVar "bindPats") (EListLit (EVar "pat"))) (EVar "s"))) (EVar "rest")))) (clause ((PVar "s") (PCons (PVar "stmt") (PVar "rest"))) (EBinOp "::" (EVar "stmt") (EApp (EApp (EVar "go") (EVar "s")) (EVar "rest")))))) (EVar "go")))
(DTypeSig false "destructuresCall" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "destructuresCall" ((PCon "CSLet" (PCon "False") (PCon "PTuple" PWild) (PCon "CApp" (PCon "CVar" PWild PWild) PWild PWild))) (EVar "True"))
(DFunDef false "destructuresCall" (PWild) (EVar "False"))
(DTypeSig false "destructured" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "destructured" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PCon "PTuple" (PVar "pats")) (PAs "rhs" (PCon "CApp" (PCon "CVar" (PVar "f") PWild) (PVar "args") PWild))) (EIf (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats")) (EApp (EApp (EVar "optionOr") (EVar "rhs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "inlineAt") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EApp (EVar "SiteTuple") (EApp (EMethodRef "length") (EVar "pats")))) (EVar "f")) (EVar "args"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "destructured" (PWild PWild PWild PWild PWild (PVar "rhs")) (EVar "rhs"))
(DTypeSig false "inlineAt" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Site") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "Option") (TyCon "CExpr"))))))))))
(DFunDef false "inlineAt" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "site") (PVar "f") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "scope")) (EApp (EVar "not") (EApp (EApp (EVar "hasRoom") (EVar "depth")) (EVar "spent")))) (EVar "None") (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "inliner") "inCallees")))) (ELam ((PVar "callee")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EFieldAccess (EVar "callee") "ceParams")) (EApp (EMethodRef "length") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EFieldAccess (EVar "callee") "ceFree")))) (EApp (EApp (EApp (EApp (EVar "profitable") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "site")) (EVar "callee")) (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "fallsThrough") (EFieldAccess (EVar "inliner") "inFacts")) (EVar "callee")) (EVar "args")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "expand") (EVar "inliner")) (EVar "depth")) (EVar "spent")) (EVar "scope")) (EVar "callee")) (EVar "args"))) (EVar "None")))))
(DTypeSig false "hasRoom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "hasRoom" ((PVar "depth") (PVar "spent")) (EBinOp "||" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "<" (EVar "depth") (EVar "inlineDepth")) (EBinOp "<" (EUnOp "!" (EVar "spent")) (EVar "inlineSiteBudget")))))
(DTypeSig false "expand" (TyFun (TyCon "Inliner") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))))))
(DFunDef false "expand" ((PVar "inliner") (PVar "depth") (PVar "spent") (PVar "scope") (PVar "callee") (PVar "args")) (EBlock (DoLet false false (PVar "budget") (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "Ref") (ELit (LInt 0))) (EVar "spent"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "budget")) (EBinOp "+" (EUnOp "!" (EVar "budget")) (ELit (LInt 1))))) (DoLet false false (PVar "n") (EUnOp "!" (EFieldAccess (EVar "inliner") "inFresh"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "inliner") "inFresh")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoLet false false (PTuple (PVar "params") (PVar "body")) (EApp (EApp (EVar "expansion") (EBinOp "++" (EBinOp "++" (ELit (LString "$inl")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (EVar "callee"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPats") (EVar "params")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "settle") (EFieldAccess (EVar "inliner") "inFacts")) (EApp (EApp (EApp (EVar "callBlock") (EVar "params")) (EVar "args")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "visit") (EVar "inliner")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "budget"))) (EVar "inner")) (EVar "body")))))))
(DTypeSig false "settle" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "settle" ((PVar "facts") (PVar "block")) (EMatch (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EVar "block")) (arm (PCon "CBlock" (PList (PCon "CSExpr" (PVar "only")))) () (EVar "only")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "expansion" (TyFun (TyCon "String") (TyFun (TyCon "Callee") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "expansion" ((PVar "suffix") (PVar "callee")) (EMatch (EApp (EApp (EVar "renameBinders") (ELam ((PVar "x")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString "")))))) (EApp (EApp (EVar "CLam") (EFieldAccess (EVar "callee") "ceParams")) (EFieldAccess (EVar "callee") "ceBody"))) (arm (PCon "CLam" (PVar "params") (PVar "body")) () (ETuple (EVar "params") (EVar "body"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "inline: renaming a lambda gave another node (internal error)"))))))
(DTypeSig false "callBlock" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "callBlock" ((PVar "params") (PVar "args") (PVar "body")) (EApp (EVar "CBlock") (EBinOp "++" (EApp (EApp (EApp (EVar "zipWith") (EApp (EVar "CSLet") (EVar "False"))) (EVar "params")) (EVar "args")) (EApp (EVar "statements") (EVar "body")))))
(DTypeSig false "statements" (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CStmt"))))
(DFunDef false "statements" ((PCon "CBlock" (PVar "stmts"))) (EVar "stmts"))
(DFunDef false "statements" ((PVar "e")) (EListLit (EApp (EVar "CSExpr") (EVar "e"))))
(DTypeSig false "fallsThrough" (TyFun (TyCon "SimplifyFacts") (TyFun (TyCon "Callee") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))))
(DFunDef false "fallsThrough" ((PVar "facts") (PVar "callee") (PVar "args")) (EBinOp "&&" (EFieldAccess (EVar "callee") "ceFallsThrough") (EApp (EVar "readsFallthrough") (EApp (EApp (EVar "simplifyExpr") (EVar "facts")) (EApp (EApp (EVar "trialBlock") (EVar "callee")) (EVar "args"))))))
(DTypeSig false "readsFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "readsFallthrough" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isFallthrough") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isFallthrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "isFallthrough" (PWild) (EVar "False"))
(DTypeSig false "skipOtherwise" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "skipOtherwise" ((PVar "e")) (EApp (EApp (EVar "rewriteExpr") (EVar "dropOtherwise")) (EVar "e")))
(DTypeSig false "dropOtherwise" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "dropOtherwise" ((PCon "CIf" (PCon "CVar" (PVar "o") PWild) (PVar "taken") PWild)) (EIf (EBinOp "==" (EVar "o") (EVar "coreOtherwise")) (EVar "taken") (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "dropOtherwise" ((PVar "e")) (EVar "e"))
(DTypeSig false "coreOtherwise" (TyCon "String"))
(DFunDef false "coreOtherwise" () (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (ELit (LString "otherwise"))))
(DTypeSig false "calleeTable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CProgram") (TyApp (TyCon "OrdMap") (TyCon "Callee"))))))
(DFunDef false "calleeTable" ((PVar "noInline") (PVar "table") (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild PWild)) (EBlock (DoLet false false (PVar "excluded") (EApp (EApp (EVar "omFromNames") (EVar "noInline")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "calleeRow") (EVar "excluded")) (EVar "table")) (EVar "b")) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds")))))
(DTypeSig false "calleeRow" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "BinderTypeTable")) (TyFun (TyCon "CBind") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Callee")) (TyApp (TyCon "OrdMap") (TyCon "Callee")))))))
(DFunDef false "calleeRow" ((PVar "excluded") (PVar "table") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) PWild (PVar "bid")) (PVar "acc")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "excluded"))) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0)))) (EMatch (EApp (EVar "varNames") (EVar "pats")) (arm (PCon "Some" (PAs "params" (PCons PWild PWild))) ((GBool (EBinOp "<=" (EApp (EVar "coreSize") (EVar "body")) (EVar "inlineBudget")))) (EBlock (DoLet false false (PVar "guarded") (EApp (EVar "skipOtherwise") (EVar "body"))) (DoLet false false (PVar "free") (EApp (EApp (EVar "freeNames") (EVar "params")) (EVar "guarded"))) (DoExpr (EIf (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "free")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ERecordCreate "Callee" ((fa "ceParams" (EVar "pats")) (fa "ceBody" (EVar "guarded")) (fa "ceFree" (EVar "free")) (fa "ceSigned" (EApp (EVar "signedReturn") (EApp (EApp (EVar "binderRowIn") (EVar "table")) (EVar "bid")))) (fa "ceBranches" (EApp (EVar "hasIf") (EVar "guarded"))) (fa "ceFallsThrough" (EApp (EVar "readsFallthrough") (EVar "guarded")))))) (EVar "acc")))))) (arm PWild () (EVar "acc"))) (EApp (EVar "__fallthrough__") (ELit LUnit))))
(DFunDef false "calleeRow" (PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "signedReturn" (TyFun (TyApp (TyCon "Option") (TyCon "BinderRow")) (TyApp (TyCon "Option") (TyCon "RuntimeType"))))
(DFunDef false "signedReturn" ((PCon "Some" (PVar "row"))) (EIf (EFieldAccess (EVar "row") "brSigned") (EFieldAccess (EVar "row") "brReturns") (EVar "None")))
(DFunDef false "signedReturn" ((PCon "None")) (EVar "None"))
(DTypeSig false "freeNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeNames" ((PVar "params") (PVar "body")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "noteFree") (EVar "seen"))) (EApp (EApp (EVar "omFromNames") (EVar "params")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "seen")))))
(DTypeSig false "noteFree" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "noteFree" ((PVar "seen") (PVar "scope") (PVar "e")) (EMatch (EApp (EVar "readName") (EVar "e")) (arm (PCon "Some" (PVar "x")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "e")))) (arm PWild () (EVar "e"))))
(DTypeSig false "readName" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "readName" ((PCon "CVar" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" ((PCon "CMethod" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" ((PCon "CDict" (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "readName" (PWild) (EVar "None"))
(DTypeSig true "coreSize" (TyFun (TyCon "CExpr") (TyCon "Int")))
(DFunDef false "coreSize" ((PVar "ex")) (EApp (EApp (EVar "coreSizeGo") (EListLit (EVar "ex"))) (ELit (LInt 0))))
(DTypeSig false "coreSizeGo" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "coreSizeGo" ((PList) (PVar "n")) (EVar "n"))
(DFunDef false "coreSizeGo" ((PCons (PVar "x") (PVar "rest")) (PVar "n")) (EIf (EBinOp ">" (EVar "n") (EVar "inlineBudget")) (EVar "n") (EMatch (EApp (EVar "coreChildren") (EVar "x")) (arm (PCon "Some" (PVar "kids")) () (EApp (EApp (EVar "coreSizeGo") (EBinOp "++" (EVar "kids") (EVar "rest"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (arm (PCon "None") () (EBinOp "+" (EVar "inlineBudget") (ELit (LInt 1)))))))
(DTypeSig false "coreChildren" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "coreChildren" ((PCon "CLit" PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CVar" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EApp (EVar "Some") (EBinOp "::" (EVar "f") (EVar "args"))))
(DFunDef false "coreChildren" ((PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EVar "Some") (EListLit (EVar "l") (EVar "r"))))
(DFunDef false "coreChildren" ((PCon "CUnOp" PWild (PVar "x") PWild)) (EApp (EVar "Some") (EListLit (EVar "x"))))
(DFunDef false "coreChildren" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EVar "Some") (EListLit (EVar "c") (EVar "t") (EVar "f"))))
(DFunDef false "coreChildren" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EApp (EVar "Some") (EListLit (EVar "e1") (EVar "e2"))))
(DFunDef false "coreChildren" ((PCon "CBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EVar "stmtExprs") (EVar "stmts"))))
(DFunDef false "coreChildren" ((PCon "CTuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "coreChildren" ((PCon "CMethod" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CDict" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "coreChildren" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "Some") (EListLit (EVar "e"))))
(DFunDef false "coreChildren" (PWild) (EVar "None"))
(DTypeSig false "stmtExprs" (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CExpr"))))
(DFunDef false "stmtExprs" ((PList)) (EListLit))
(DFunDef false "stmtExprs" ((PCons (PCon "CSExpr" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
(DFunDef false "stmtExprs" ((PCons (PCon "CSLet" PWild PWild (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
(DFunDef false "stmtExprs" ((PCons (PCon "CSAssign" PWild (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "stmtExprs") (EVar "rest"))))
