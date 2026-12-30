# META
source_lines=324
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_stamp.mdk - the binding-reference stamp: each `EVar`
-- becomes an `ERef` that names its binder, and each constructor and record head
-- gets its origin.

import support.stage_count.{stageBump}
import frontend.ast.{
  patBinders, NameRef(..), BinderId, Ident(..), Ns(..), identOriginFold,
  mkIdent, letBindName, Loc(..), TyConOrigin(..), Pat(..), Guard(..), Arm(..),
  DoStmt(..), InterpPart(..), GuardArm(..), Section(..), FunClause(..),
  LetBind(..), Expr(..), PropParam(..), MethodDefault(..), IfaceMethod(..),
  ImplMethod(..), Decl(..)
}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import support.util.{reverseL}
import frontend.let_order.{orderLetGroup}
import frontend.name_scope.{fillPatHeads, fillRecordNode}

-- ── binding-reference stamping (stampTopScope, stampExpr) ───────────────────
-- Stamps every surviving plain `EVar x` occurrence with the binder it names
-- (`ERef x ref`): `Local` the BinderId of a lambda/function parameter, `let`,
-- `where`, pattern, guard-bind or do-bind binder, `Global` the identity of one of
-- the module's own top-level value binders; a name neither holds is answered by
-- the module's scope (`stampDeclWith`'s `reference`: an imported, prelude,
-- `$core.n`, qualified `A.n` or own-method name, and a constructor, is `Global` its
-- declaration, the spelling unchanged).  An alias-qualified constructor reaches
-- this walk already stamped by the alias strip (`unqualCtorOcc`).  A name no
-- binder holds and the scope binds to none or to two declarations (a reported
-- resolve error), and a hint stay a plain `EVar`.
--
-- The same walk writes into every constructor and record head of a pattern, a
-- record construction and a variant update the module that declares what the
-- scope binds its spelling to (`fillPatHeads`, `fillRecordNode`).  An
-- alias-qualified head reaches it already filled by the alias strip, which fills
-- from the spelling written before it shortens `A.C` to `C`.
--
-- Typecheck reads the top-level case as the integer id its `schemeObligationsRef`
-- keys by (name, id): a `Global` occurrence takes the id `schemeDefIdsRef` holds for
-- its name, a `Local` one reads as id 0, the bare-name fallback.
--
-- Runs inside typecheck's module driver (`tc_module.mdk`, `checkBodyImpl`), once over
-- the whole module and before it is marked.  The walk is a pure
-- deterministic left-to-right traversal.  The stamped tree is stripped back to
-- `EVar` by `private_mangle` before the emitter sees it.

-- The scope env is a SINGLE threaded OrdMap (name -> NameRef), extended by
-- shadow-INSERT (never a cons'd frame list): a local binder inserts its names
-- over whatever a lookup would otherwise find, so an inner `g` hides a top-level
-- `g`, and a lookup is O(log n) however deep the reference sits.  A frame-list
-- scope makes N sequential lets an O(depth) walk per EVar, O(depth^2) over the
-- body (the scoperefs shape, #1031).

-- The scope: the module's top-level table, and the locals shadow-inserted over it.
-- Keeping them apart keeps every local insert O(log locals) instead of
-- O(log module size) allocation; a lookup tries the locals first, so a local still
-- hides a top-level name, and the module's scope answers last, as a function: a
-- table per module would copy every import's surface.  The scope answers twice:
-- an occurrence's spelling in its namespace, and a constructor or record head,
-- which is the namespace answer at `NsCtor`.
data StampEnv =
  StampEnv (String -> Option NameRef) (String -> Option NameRef) (OrdMap NameRef) (OrdMap NameRef)

stampLookup : String -> StampEnv -> Option NameRef
-- `orElse` is strict in its second argument, so the `top` and scope probes would run on
-- every `EVar` even when a local answers it; the scope probe walks the whole ladder.
-- lint-disable-next-line rule-orelse-staircase
stampLookup n (StampEnv reference _ top locals) = match omLookup n locals
  Some r => Some r
  None => match omLookup n top
    Some r => Some r
    None => reference n

-- shadow-insert every binder of [binders] as a `Local`.  Binders insert
-- left-to-right so a later name in the same list wins a same-name collision.
insertBinders : List (String, BinderId) -> StampEnv -> StampEnv
insertBinders [] env = env
insertBinders ((n, b) :: rest) (StampEnv reference heads top locals) =
  insertBinders
    rest
    (StampEnv reference heads top (omInsert n (Local b) locals))

insertPat : Pat -> StampEnv -> StampEnv
insertPat p env = insertBinders (patBinders p) env

-- [p] with every constructor and record head carrying the declaration the
-- module's scope binds its spelling to (`fillPatHeads`).
stampPat : StampEnv -> Pat -> Pat
stampPat (StampEnv _ heads _ _) = fillPatHeads (headOrigin heads)

-- The origin of a head spelled [c]: the declaring module of what [answer] binds
-- the spelling to, `OriginBuiltin` for a head or label the language provides.
-- Only an `OriginUnresolved` head is written, so a tree that already carries an
-- origin keeps it however often a walk runs.
export
headOrigin : (String -> Option NameRef) -> String -> TyConOrigin -> TyConOrigin
headOrigin answer c OriginUnresolved = match answer c
  Some (Global (Ident _ o _)) => identOriginFold OriginBuiltin OriginModule o
  _ => OriginUnresolved
headOrigin _ _ o = o

-- [body] stamped under the binders of [pats], shadow-inserted in signature
-- order — a LATER param's name wins a same-name collision.
stampBody : StampEnv -> List Pat -> Expr -> Expr
stampBody env [] body = stampExpr env body
stampBody env (p :: rest) body = stampBody (insertPat p env) rest body

letBinders : List LetBind -> List (String, BinderId)
letBinders binds = map (b => (letBindName b, letBindBinderId b)) binds

letBindBinderId : LetBind -> BinderId
letBindBinderId (LetBind _ _ _ b) = b

propParamBinder : PropParam -> (String, BinderId)
propParamBinder (PropParam x _ b _) = (x, b)

-- top-level value binder names, in decl order (DFunDef + DLetGroup members).
topBinderNames : List Decl -> List String
topBinderNames [] = []
topBinderNames ((DFunDef _ n _ _ _ _) :: rest) = n :: topBinderNames rest
topBinderNames ((DLetGroup _ binds) :: rest) =
  map letBindName binds ++ topBinderNames rest
topBinderNames ((DAttrib _ d) :: rest) = topBinderNames (d :: rest)
topBinderNames (_ :: rest) = topBinderNames rest

-- ── the walk ────────────────────────────────────────────────────────────────
stampExpr : StampEnv -> Expr -> Expr
stampExpr _ (e@(ELit _ | ENumLit _ _ _ | EWideLit _ _ _ _ | EMethodRef _ | EDictApp _ | EMethodAt _ _ _ | EDictAt _ _ _ | EVarAt _ _ | ERef _ _)) =
  e
stampExpr env (e@(EVar n)) = match stampLookup n env
  Some r => ERef n r
  None => e
stampExpr env (EApp f x) = EApp (stampExpr env f) (stampExpr env x)
stampExpr env (ELam pats body) =
  ELam (map (stampPat env) pats) (stampBody env pats body)
stampExpr env (ELet m isRec pat e1 e2) = stampLet env m isRec pat e1 e2
stampExpr env (ELetGroup binds body) = stampLetGroup env binds body
stampExpr env (EMatch e0 arms) =
  EMatch (stampExpr env e0) (map (stampArm env) arms)
stampExpr env (EIf c t el) =
  EIf (stampExpr env c) (stampExpr env t) (stampExpr env el)
stampExpr env (EBinOp op a b r) =
  EBinOp op (stampExpr env a) (stampExpr env b) r
stampExpr env (EUnOp op a r) = EUnOp op (stampExpr env a) r
stampExpr env (EInfix op a b) = EInfix op (stampExpr env a) (stampExpr env b)
stampExpr env (EFieldAccess e0 f r) = EFieldAccess (stampExpr env e0) f r
stampExpr env (ETuple es) = ETuple (map (stampExpr env) es)
stampExpr env (EListLit es) = EListLit (map (stampExpr env) es)
stampExpr env (EArrayLit es) = EArrayLit (map (stampExpr env) es)
stampExpr env (ERangeList lo hi incl) =
  ERangeList (stampExpr env lo) (stampExpr env hi) incl
stampExpr env (ERangeArray lo hi incl) =
  ERangeArray (stampExpr env lo) (stampExpr env hi) incl
stampExpr env (ESlice e0 lo hi incl) =
  ESlice (stampExpr env e0) (stampExpr env lo) (stampExpr env hi) incl
stampExpr env (EIndex e0 i) = EIndex (stampExpr env e0) (stampExpr env i)
stampExpr env (EAnnot e0 t) = EAnnot (stampExpr env e0) t
stampExpr env (EHeadAnnot e0 t) = EHeadAnnot (stampExpr env e0) t
stampExpr env (EBlock stmts) = EBlock (stampStmts env stmts)
stampExpr env (EDo d stmts) = EDo d (stampStmts env stmts)
stampExpr env (EStringInterp parts) =
  EStringInterp (map (stampInterp env) parts)
stampExpr env (EGuards arms) = EGuards (map (stampGuardArm env) arms)
stampExpr (env@(StampEnv _ heads _ _)) (e@(ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _)) =
  fillRecordNode (headOrigin heads) (stampExpr env) e
stampExpr env (EMapLit n kvs) = EMapLit n (map (stampKv env) kvs)
stampExpr env (ESetLit n es) = ESetLit n (map (stampExpr env) es)
stampExpr env (EAsPat x e0) = EAsPat x (stampExpr env e0)
stampExpr env (EOrPat es) = EOrPat (map (stampExpr env) es)
stampExpr env (ESection s) = ESection (stampSection env s)
stampExpr env (ELoc l e) = ELoc l (stampExpr env e)
stampExpr env (EDoOrigin l e) = EDoOrigin l (stampExpr env e)

stampLet : StampEnv -> Loc -> Bool -> Pat -> Expr -> Expr -> Expr
stampLet env m True (PVar f fl bid) e1 e2 =
  let inner = insertBinders [(f, bid)] env
  ELet m True (PVar f fl bid) (stampExpr inner e1) (stampExpr inner e2)
stampLet env m isRec pat e1 e2 =
  ELet m isRec (stampPat env pat) (stampExpr env e1) (stampBody env [pat] e2)

-- The members leave here in the order they run (`frontend/let_order.mdk`): every engine
-- installs them in list order, and the order reads the stamps the members now carry.
stampLetGroup : StampEnv -> List LetBind -> Expr -> Expr
stampLetGroup env binds body =
  let groupScope = insertBinders (letBinders binds) env
  ELetGroup
    (orderLetGroup (map (stampLetBind groupScope) binds))
    (stampExpr groupScope body)

stampLetBind : StampEnv -> LetBind -> LetBind
stampLetBind groupScope (LetBind name clauses site bid) =
  LetBind name (map (stampClause groupScope) clauses) site bid

stampClause : StampEnv -> FunClause -> FunClause
stampClause groupScope (FunClause pats body) =
  FunClause (map (stampPat groupScope) pats) (stampBody groupScope pats body)

stampArm : StampEnv -> Arm -> Arm
stampArm env (Arm pat gs body) =
  let scope0 = insertPat pat env
  let (gs2, scope2) = stampGuards scope0 gs
  Arm (stampPat env pat) gs2 (stampExpr scope2 body)

stampGuards : StampEnv -> List Guard -> (List Guard, StampEnv)
stampGuards scope [] = ([], scope)
stampGuards scope ((GBool e) :: rest) =
  let (rest2, scope2) = stampGuards scope rest
  (GBool (stampExpr scope e) :: rest2, scope2)
stampGuards scope ((GBind p e) :: rest) =
  let e2 = stampExpr scope e
  let (rest2, scope2) = stampGuards (insertPat p scope) rest
  (GBind (stampPat scope p) e2 :: rest2, scope2)

stampGuardArm : StampEnv -> GuardArm -> GuardArm
stampGuardArm env (GuardArm gs body) =
  let (gs2, scope2) = stampGuards env gs
  GuardArm gs2 (stampExpr scope2 body)

stampStmts : StampEnv -> List DoStmt -> List DoStmt
stampStmts _ [] = []
stampStmts env ((DoExpr e) :: rest) =
  DoExpr (stampExpr env e) :: stampStmts env rest
stampStmts env ((DoLet m r p e site) :: rest) =
  let inner = insertPat p env
  DoLet m r (stampPat env p) (stampExpr (if r then inner else env) e) site
    :: stampStmts inner rest
stampStmts env ((DoBind p e) :: rest) =
  DoBind (stampPat env p) (stampExpr env e) :: stampStmts (insertPat p env) rest
stampStmts env ((DoAssign x e) :: rest) =
  DoAssign x (stampExpr env e) :: stampStmts env rest

stampInterp : StampEnv -> InterpPart -> InterpPart
stampInterp _ (p@(InterpStr _)) = p
stampInterp env (InterpExpr e) = InterpExpr (stampExpr env e)

stampKv : StampEnv -> (Expr, Expr) -> (Expr, Expr)
stampKv env (k, v) = (stampExpr env k, stampExpr env v)

stampSection : StampEnv -> Section -> Section
stampSection _ (sec@(SecBare _ _)) = sec
stampSection env (SecRight op e at) = SecRight op (stampExpr env e) at
stampSection env (SecLeft e op at) = SecLeft (stampExpr env e) op at

-- ── decl-level walk ─────────────────────────────────────────────────────────
-- Each top-level fn's params shadow-insert (id 0) over `top`; sibling top-level
-- names resolve through `top` to their minted id.
stampDecl : StampEnv -> Decl -> Decl
stampDecl top (DFunDef p n pats body site bid) =
  DFunDef p n (map (stampPat top) pats) (stampBody top pats body) site bid
stampDecl top (DProp p n params loc body) =
  DProp
    p
    n
    params
    loc
    (stampExpr (insertBinders (map propParamBinder params) top) body)
stampDecl top (DTest p n loc body) = DTest p n loc (stampExpr top body)
stampDecl top (DLetGroup p binds) = DLetGroup p (map (stampLetBind top) binds)
stampDecl top (d@(DInterface { methods, ... })) =
  DInterface { d | methods = map (stampIfaceMethod top) methods }
stampDecl top (d@(DImpl { methods, ... })) =
  DImpl { d | methods = map (stampImplMethod top) methods }
stampDecl top (DAttrib attrs inner) = DAttrib attrs (stampDecl top inner)
stampDecl _ (d@(DTypeSig _ _ _ _ | DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DTypeAlias {} | DNewtype {})) =
  d

stampIfaceMethod : StampEnv -> IfaceMethod -> IfaceMethod
stampIfaceMethod _ (IfaceMethod nm ty None mloc) = IfaceMethod nm ty None mloc
stampIfaceMethod top (IfaceMethod nm ty (Some (MethodDefault clauses)) mloc) =
  IfaceMethod nm ty (Some (MethodDefault (map (stampClause top) clauses))) mloc

stampImplMethod : StampEnv -> ImplMethod -> ImplMethod
stampImplMethod top (ImplMethod nm pats body) =
  ImplMethod nm (map (stampPat top) pats) (stampBody top pats body)

-- Mints the top-level binder ids: the scope (name → `Global` identity) and the
-- defIds pair list, which typecheck's `registerSchemeObligations` reads to key a
-- top-level member's obligations.  The walk over that scope is `stampDecl`, called
-- over the module by typecheck's module driver (`tc_module.mdk`).
-- The whole scope env — top-level AND every local nesting depth — is ONE threaded
-- OrdMap, so a lookup is O(log n) regardless of decl count OR local-scope depth;
-- the second result is the deduped (name, id) pair list its typecheck consumers
-- expect.
export
stampTopScope : String -> List Decl -> (OrdMap NameRef, List (String, Int))
stampTopScope mid decls =
  -- Counted as the typechecker's per-module entry: valid only while checkBodyImpl is the sole caller, once per module (user modules + prelude); a second caller must not bump.
  stageBump "typecheck.module"
  let (ids, scope) =
    mintTop (OriginModule mid) 1 (topBinderNames decls) [] omEmpty
  (scope, reverseL ids)

-- Numbers the distinct names from `i` (ids are 1-based; 0 is sentinel) and mints
-- each one's `Global` identity in one pass; a repeated name keeps its first id.
-- `ids` accumulates reversed.
mintTop : TyConOrigin ->
  Int ->
  List String ->
  List (String, Int) ->
  OrdMap NameRef ->
  (List (String, Int), OrdMap NameRef)
mintTop _ _ [] ids scope = (ids, scope)
mintTop origin i (n :: rest) ids scope = match omLookup n scope
  Some _ => mintTop origin i rest ids scope
  None => match mkIdent NsValue origin n
    Some ident =>
      mintTop
        origin
        (i + 1)
        rest
        ((n, i) :: ids)
        (omInsert n (Global ident) scope)
    None => mintTop origin i rest ids scope

-- Stamps one declaration: [reference] answers a spelling the module's scope binds
-- (`ScopeAnswers.saReference` at the module's id), [heads] a constructor or record
-- head (`ScopeAnswers.saNamespace` at `NsCtor`), [top] the module's own top-level
-- binders (`stampTopScope`).
export
stampDeclWith : (String -> Option NameRef) ->
  (String -> Option NameRef) ->
  OrdMap NameRef ->
  Decl ->
  Decl
stampDeclWith reference heads top d =
  stampDecl (StampEnv reference heads top omEmpty) d
# DESUGAR
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "patBinders" false) (mem "NameRef" true) (mem "BinderId" false) (mem "Ident" true) (mem "Ns" true) (mem "identOriginFold" false) (mem "mkIdent" false) (mem "letBindName" false) (mem "Loc" true) (mem "TyConOrigin" true) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Decl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "let_order") ((mem "orderLetGroup" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "fillPatHeads" false) (mem "fillRecordNode" false))))
(DData Private "StampEnv" () ((variant "StampEnv" (ConPos (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyApp (TyCon "OrdMap") (TyCon "NameRef"))))) ())
(DTypeSig false "stampLookup" (TyFun (TyCon "String") (TyFun (TyCon "StampEnv") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DFunDef false "stampLookup" ((PVar "n") (PCon "StampEnv" (PVar "reference") PWild (PVar "top") (PVar "locals"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "locals")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "top")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EVar "reference") (EVar "n")))))))
(DTypeSig false "insertBinders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "StampEnv") (TyCon "StampEnv"))))
(DFunDef false "insertBinders" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "insertBinders" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PCon "StampEnv" (PVar "reference") (PVar "heads") (PVar "top") (PVar "locals"))) (EApp (EApp (EVar "insertBinders") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "StampEnv") (EVar "reference")) (EVar "heads")) (EVar "top")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "Local") (EVar "b"))) (EVar "locals")))))
(DTypeSig false "insertPat" (TyFun (TyCon "Pat") (TyFun (TyCon "StampEnv") (TyCon "StampEnv"))))
(DFunDef false "insertPat" ((PVar "p") (PVar "env")) (EApp (EApp (EVar "insertBinders") (EApp (EVar "patBinders") (EVar "p"))) (EVar "env")))
(DTypeSig false "stampPat" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "stampPat" ((PCon "StampEnv" PWild (PVar "heads") PWild PWild)) (EApp (EVar "fillPatHeads") (EApp (EVar "headOrigin") (EVar "heads"))))
(DTypeSig true "headOrigin" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))))
(DFunDef false "headOrigin" ((PVar "answer") (PVar "c") (PCon "OriginUnresolved")) (EMatch (EApp (EVar "answer") (EVar "c")) (arm (PCon "Some" (PCon "Global" (PCon "Ident" PWild (PVar "o") PWild))) () (EApp (EApp (EApp (EVar "identOriginFold") (EVar "OriginBuiltin")) (EVar "OriginModule")) (EVar "o"))) (arm PWild () (EVar "OriginUnresolved"))))
(DFunDef false "headOrigin" (PWild PWild (PVar "o")) (EVar "o"))
(DTypeSig false "stampBody" (TyFun (TyCon "StampEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "stampBody" ((PVar "env") (PList) (PVar "body")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "body")))
(DFunDef false "stampBody" ((PVar "env") (PCons (PVar "p") (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EVar "stampBody") (EApp (EApp (EVar "insertPat") (EVar "p")) (EVar "env"))) (EVar "rest")) (EVar "body")))
(DTypeSig false "letBinders" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "letBinders" ((PVar "binds")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "letBindName") (EVar "b")) (EApp (EVar "letBindBinderId") (EVar "b"))))) (EVar "binds")))
(DTypeSig false "letBindBinderId" (TyFun (TyCon "LetBind") (TyCon "BinderId")))
(DFunDef false "letBindBinderId" ((PCon "LetBind" PWild PWild PWild (PVar "b"))) (EVar "b"))
(DTypeSig false "propParamBinder" (TyFun (TyCon "PropParam") (TyTuple (TyCon "String") (TyCon "BinderId"))))
(DFunDef false "propParamBinder" ((PCon "PropParam" (PVar "x") PWild (PVar "b") PWild)) (ETuple (EVar "x") (EVar "b")))
(DTypeSig false "topBinderNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topBinderNames" ((PList)) (EListLit))
(DFunDef false "topBinderNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "topBinderNames") (EVar "rest"))))
(DFunDef false "topBinderNames" ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds")) (EApp (EVar "topBinderNames") (EVar "rest"))))
(DFunDef false "topBinderNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "topBinderNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "topBinderNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "topBinderNames") (EVar "rest")))
(DTypeSig false "stampExpr" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "stampExpr" (PWild (PAs "e" (POr (PCon "ELit" PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild)))) (EVar "e"))
(DFunDef false "stampExpr" ((PVar "env") (PAs "e" (PCon "EVar" (PVar "n")))) (EMatch (EApp (EApp (EVar "stampLookup") (EVar "n")) (EVar "env")) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "ERef") (EVar "n")) (EVar "r"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "f"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "x"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "ELam") (EApp (EApp (EVar "map") (EApp (EVar "stampPat") (EVar "env"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "env")) (EVar "pats")) (EVar "body"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ELet" (PVar "m") (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stampLet") (EVar "env")) (EVar "m")) (EVar "isRec")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "stampLetGroup") (EVar "env")) (EVar "binds")) (EVar "body")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EApp (EApp (EVar "EMatch") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EApp (EApp (EVar "map") (EApp (EVar "stampArm") (EVar "env"))) (EVar "arms"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EApp (EApp (EApp (EVar "EIf") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "c"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "t"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "el"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "a"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "b"))) (EVar "r")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EUnOp" (PVar "op") (PVar "a") (PVar "r"))) (EApp (EApp (EApp (EVar "EUnOp") (EVar "op")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "a"))) (EVar "r")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "a"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "b"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EFieldAccess" (PVar "e0") (PVar "f") (PVar "r"))) (EApp (EApp (EApp (EVar "EFieldAccess") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EVar "f")) (EVar "r")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ETuple" (PVar "es"))) (EApp (EVar "ETuple") (EApp (EApp (EVar "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EListLit" (PVar "es"))) (EApp (EVar "EListLit") (EApp (EApp (EVar "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "EArrayLit") (EApp (EApp (EVar "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "ERangeList") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "ERangeArray") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "ESlice") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EApp (EApp (EVar "EIndex") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "i"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EAnnot") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EVar "t")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EVar "t")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EVar "stampStmts") (EVar "env")) (EVar "stmts"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "EDo") (EVar "d")) (EApp (EApp (EVar "stampStmts") (EVar "env")) (EVar "stmts"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "EStringInterp") (EApp (EApp (EVar "map") (EApp (EVar "stampInterp") (EVar "env"))) (EVar "parts"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EGuards" (PVar "arms"))) (EApp (EVar "EGuards") (EApp (EApp (EVar "map") (EApp (EVar "stampGuardArm") (EVar "env"))) (EVar "arms"))))
(DFunDef false "stampExpr" ((PAs "env" (PCon "StampEnv" PWild (PVar "heads") PWild PWild)) (PAs "e" (POr (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild)))) (EApp (EApp (EApp (EVar "fillRecordNode") (EApp (EVar "headOrigin") (EVar "heads"))) (EApp (EVar "stampExpr") (EVar "env"))) (EVar "e")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "EMapLit") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "stampKv") (EVar "env"))) (EVar "kvs"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "ESetLit") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EAsPat" (PVar "x") (PVar "e0"))) (EApp (EApp (EVar "EAsPat") (EVar "x")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EOrPat" (PVar "es"))) (EApp (EVar "EOrPat") (EApp (EApp (EVar "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ESection" (PVar "s"))) (EApp (EVar "ESection") (EApp (EApp (EVar "stampSection") (EVar "env")) (EVar "s"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))))
(DTypeSig false "stampLet" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr"))))))))
(DFunDef false "stampLet" ((PVar "env") (PVar "m") (PCon "True") (PCon "PVar" (PVar "f") (PVar "fl") (PVar "bid")) (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EListLit (ETuple (EVar "f") (EVar "bid")))) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "True")) (EApp (EApp (EApp (EVar "PVar") (EVar "f")) (EVar "fl")) (EVar "bid"))) (EApp (EApp (EVar "stampExpr") (EVar "inner")) (EVar "e1"))) (EApp (EApp (EVar "stampExpr") (EVar "inner")) (EVar "e2"))))))
(DFunDef false "stampLet" ((PVar "env") (PVar "m") (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2")) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "isRec")) (EApp (EApp (EVar "stampPat") (EVar "env")) (EVar "pat"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e1"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "env")) (EListLit (EVar "pat"))) (EVar "e2"))))
(DTypeSig false "stampLetGroup" (TyFun (TyCon "StampEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "stampLetGroup" ((PVar "env") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "groupScope") (EApp (EApp (EVar "insertBinders") (EApp (EVar "letBinders") (EVar "binds"))) (EVar "env"))) (DoExpr (EApp (EApp (EVar "ELetGroup") (EApp (EVar "orderLetGroup") (EApp (EApp (EVar "map") (EApp (EVar "stampLetBind") (EVar "groupScope"))) (EVar "binds")))) (EApp (EApp (EVar "stampExpr") (EVar "groupScope")) (EVar "body"))))))
(DTypeSig false "stampLetBind" (TyFun (TyCon "StampEnv") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "stampLetBind" ((PVar "groupScope") (PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "stampClause") (EVar "groupScope"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "stampClause" (TyFun (TyCon "StampEnv") (TyFun (TyCon "FunClause") (TyCon "FunClause"))))
(DFunDef false "stampClause" ((PVar "groupScope") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "FunClause") (EApp (EApp (EVar "map") (EApp (EVar "stampPat") (EVar "groupScope"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "groupScope")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "stampArm" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Arm") (TyCon "Arm"))))
(DFunDef false "stampArm" ((PVar "env") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PVar "scope0") (EApp (EApp (EVar "insertPat") (EVar "pat")) (EVar "env"))) (DoLet false false (PTuple (PVar "gs2") (PVar "scope2")) (EApp (EApp (EVar "stampGuards") (EVar "scope0")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "stampPat") (EVar "env")) (EVar "pat"))) (EVar "gs2")) (EApp (EApp (EVar "stampExpr") (EVar "scope2")) (EVar "body"))))))
(DTypeSig false "stampGuards" (TyFun (TyCon "StampEnv") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyTuple (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "StampEnv")))))
(DFunDef false "stampGuards" ((PVar "scope") (PList)) (ETuple (EListLit) (EVar "scope")))
(DFunDef false "stampGuards" ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "scope2")) (EApp (EApp (EVar "stampGuards") (EVar "scope")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "GBool") (EApp (EApp (EVar "stampExpr") (EVar "scope")) (EVar "e"))) (EVar "rest2")) (EVar "scope2")))))
(DFunDef false "stampGuards" ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "e2") (EApp (EApp (EVar "stampExpr") (EVar "scope")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "scope2")) (EApp (EApp (EVar "stampGuards") (EApp (EApp (EVar "insertPat") (EVar "p")) (EVar "scope"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "GBind") (EApp (EApp (EVar "stampPat") (EVar "scope")) (EVar "p"))) (EVar "e2")) (EVar "rest2")) (EVar "scope2")))))
(DTypeSig false "stampGuardArm" (TyFun (TyCon "StampEnv") (TyFun (TyCon "GuardArm") (TyCon "GuardArm"))))
(DFunDef false "stampGuardArm" ((PVar "env") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "gs2") (PVar "scope2")) (EApp (EApp (EVar "stampGuards") (EVar "env")) (EVar "gs"))) (DoExpr (EApp (EApp (EVar "GuardArm") (EVar "gs2")) (EApp (EApp (EVar "stampExpr") (EVar "scope2")) (EVar "body"))))))
(DTypeSig false "stampStmts" (TyFun (TyCon "StampEnv") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "stampStmts" (PWild (PList)) (EListLit))
(DFunDef false "stampStmts" ((PVar "env") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "DoExpr") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EApp (EApp (EVar "stampStmts") (EVar "env")) (EVar "rest"))))
(DFunDef false "stampStmts" ((PVar "env") (PCons (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertPat") (EVar "p")) (EVar "env"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "stampPat") (EVar "env")) (EVar "p"))) (EApp (EApp (EVar "stampExpr") (EIf (EVar "r") (EVar "inner") (EVar "env"))) (EVar "e"))) (EVar "site")) (EApp (EApp (EVar "stampStmts") (EVar "inner")) (EVar "rest"))))))
(DFunDef false "stampStmts" ((PVar "env") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "DoBind") (EApp (EApp (EVar "stampPat") (EVar "env")) (EVar "p"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EApp (EApp (EVar "stampStmts") (EApp (EApp (EVar "insertPat") (EVar "p")) (EVar "env"))) (EVar "rest"))))
(DFunDef false "stampStmts" ((PVar "env") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "DoAssign") (EVar "x")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EApp (EApp (EVar "stampStmts") (EVar "env")) (EVar "rest"))))
(DTypeSig false "stampInterp" (TyFun (TyCon "StampEnv") (TyFun (TyCon "InterpPart") (TyCon "InterpPart"))))
(DFunDef false "stampInterp" (PWild (PAs "p" (PCon "InterpStr" PWild))) (EVar "p"))
(DFunDef false "stampInterp" ((PVar "env") (PCon "InterpExpr" (PVar "e"))) (EApp (EVar "InterpExpr") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))))
(DTypeSig false "stampKv" (TyFun (TyCon "StampEnv") (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "stampKv" ((PVar "env") (PTuple (PVar "k") (PVar "v"))) (ETuple (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "k")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "v"))))
(DTypeSig false "stampSection" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Section") (TyCon "Section"))))
(DFunDef false "stampSection" (PWild (PAs "sec" (PCon "SecBare" PWild PWild))) (EVar "sec"))
(DFunDef false "stampSection" ((PVar "env") (PCon "SecRight" (PVar "op") (PVar "e") (PVar "at"))) (EApp (EApp (EApp (EVar "SecRight") (EVar "op")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EVar "at")))
(DFunDef false "stampSection" ((PVar "env") (PCon "SecLeft" (PVar "e") (PVar "op") (PVar "at"))) (EApp (EApp (EApp (EVar "SecLeft") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EVar "op")) (EVar "at")))
(DTypeSig false "stampDecl" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DFunDef" (PVar "p") (PVar "n") (PVar "pats") (PVar "body") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "p")) (EVar "n")) (EApp (EApp (EVar "map") (EApp (EVar "stampPat") (EVar "top"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "top")) (EVar "pats")) (EVar "body"))) (EVar "site")) (EVar "bid")))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DProp" (PVar "p") (PVar "n") (PVar "params") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "p")) (EVar "n")) (EVar "params")) (EVar "loc")) (EApp (EApp (EVar "stampExpr") (EApp (EApp (EVar "insertBinders") (EApp (EApp (EVar "map") (EVar "propParamBinder")) (EVar "params"))) (EVar "top"))) (EVar "body"))))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DTest" (PVar "p") (PVar "n") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "p")) (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "stampExpr") (EVar "top")) (EVar "body"))))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DLetGroup" (PVar "p") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "p")) (EApp (EApp (EVar "map") (EApp (EVar "stampLetBind") (EVar "top"))) (EVar "binds"))))
(DFunDef false "stampDecl" ((PVar "top") (PAs "d" (PRec "DInterface" ((rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EApp (EVar "map") (EApp (EVar "stampIfaceMethod") (EVar "top"))) (EVar "methods"))))))
(DFunDef false "stampDecl" ((PVar "top") (PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EApp (EVar "map") (EApp (EVar "stampImplMethod") (EVar "top"))) (EVar "methods"))))))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDecl") (EVar "top")) (EVar "inner"))))
(DFunDef false "stampDecl" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
(DTypeSig false "stampIfaceMethod" (TyFun (TyCon "StampEnv") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "stampIfaceMethod" (PWild (PCon "IfaceMethod" (PVar "nm") (PVar "ty") (PCon "None") (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "nm")) (EVar "ty")) (EVar "None")) (EVar "mloc")))
(DFunDef false "stampIfaceMethod" ((PVar "top") (PCon "IfaceMethod" (PVar "nm") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "nm")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EApp (EApp (EVar "map") (EApp (EVar "stampClause") (EVar "top"))) (EVar "clauses"))))) (EVar "mloc")))
(DTypeSig false "stampImplMethod" (TyFun (TyCon "StampEnv") (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod"))))
(DFunDef false "stampImplMethod" ((PVar "top") (PCon "ImplMethod" (PVar "nm") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "nm")) (EApp (EApp (EVar "map") (EApp (EVar "stampPat") (EVar "top"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "top")) (EVar "pats")) (EVar "body"))))
(DTypeSig true "stampTopScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "stampTopScope" ((PVar "mid") (PVar "decls")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "typecheck.module")))) (DoLet false false (PTuple (PVar "ids") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EVar "mintTop") (EApp (EVar "OriginModule") (EVar "mid"))) (ELit (LInt 1))) (EApp (EVar "topBinderNames") (EVar "decls"))) (EListLit)) (EVar "omEmpty"))) (DoExpr (ETuple (EVar "scope") (EApp (EVar "reverseL") (EVar "ids"))))))
(DTypeSig false "mintTop" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyCon "NameRef")))))))))
(DFunDef false "mintTop" (PWild PWild (PList) (PVar "ids") (PVar "scope")) (ETuple (EVar "ids") (EVar "scope")))
(DFunDef false "mintTop" ((PVar "origin") (PVar "i") (PCons (PVar "n") (PVar "rest")) (PVar "ids") (PVar "scope")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "scope")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "mintTop") (EVar "origin")) (EVar "i")) (EVar "rest")) (EVar "ids")) (EVar "scope"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EVar "origin")) (EVar "n")) (arm (PCon "Some" (PVar "ident")) () (EApp (EApp (EApp (EApp (EApp (EVar "mintTop") (EVar "origin")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (ETuple (EVar "n") (EVar "i")) (EVar "ids"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "Global") (EVar "ident"))) (EVar "scope")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "mintTop") (EVar "origin")) (EVar "i")) (EVar "rest")) (EVar "ids")) (EVar "scope")))))))
(DTypeSig true "stampDeclWith" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyFun (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "stampDeclWith" ((PVar "reference") (PVar "heads") (PVar "top") (PVar "d")) (EApp (EApp (EVar "stampDecl") (EApp (EApp (EApp (EApp (EVar "StampEnv") (EVar "reference")) (EVar "heads")) (EVar "top")) (EVar "omEmpty"))) (EVar "d")))
# MARK
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "patBinders" false) (mem "NameRef" true) (mem "BinderId" false) (mem "Ident" true) (mem "Ns" true) (mem "identOriginFold" false) (mem "mkIdent" false) (mem "letBindName" false) (mem "Loc" true) (mem "TyConOrigin" true) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true) (mem "PropParam" true) (mem "MethodDefault" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "Decl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false))))
(DUse false (UseGroup ("frontend" "let_order") ((mem "orderLetGroup" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "fillPatHeads" false) (mem "fillRecordNode" false))))
(DData Private "StampEnv" () ((variant "StampEnv" (ConPos (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyApp (TyCon "OrdMap") (TyCon "NameRef"))))) ())
(DTypeSig false "stampLookup" (TyFun (TyCon "String") (TyFun (TyCon "StampEnv") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DFunDef false "stampLookup" ((PVar "n") (PCon "StampEnv" (PVar "reference") PWild (PVar "top") (PVar "locals"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "locals")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "top")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EVar "reference") (EVar "n")))))))
(DTypeSig false "insertBinders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId"))) (TyFun (TyCon "StampEnv") (TyCon "StampEnv"))))
(DFunDef false "insertBinders" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "insertBinders" ((PCons (PTuple (PVar "n") (PVar "b")) (PVar "rest")) (PCon "StampEnv" (PVar "reference") (PVar "heads") (PVar "top") (PVar "locals"))) (EApp (EApp (EVar "insertBinders") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "StampEnv") (EVar "reference")) (EVar "heads")) (EVar "top")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "Local") (EVar "b"))) (EVar "locals")))))
(DTypeSig false "insertPat" (TyFun (TyCon "Pat") (TyFun (TyCon "StampEnv") (TyCon "StampEnv"))))
(DFunDef false "insertPat" ((PVar "p") (PVar "env")) (EApp (EApp (EVar "insertBinders") (EApp (EVar "patBinders") (EVar "p"))) (EVar "env")))
(DTypeSig false "stampPat" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "stampPat" ((PCon "StampEnv" PWild (PVar "heads") PWild PWild)) (EApp (EVar "fillPatHeads") (EApp (EVar "headOrigin") (EVar "heads"))))
(DTypeSig true "headOrigin" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin")))))
(DFunDef false "headOrigin" ((PVar "answer") (PVar "c") (PCon "OriginUnresolved")) (EMatch (EApp (EVar "answer") (EVar "c")) (arm (PCon "Some" (PCon "Global" (PCon "Ident" PWild (PVar "o") PWild))) () (EApp (EApp (EApp (EVar "identOriginFold") (EVar "OriginBuiltin")) (EVar "OriginModule")) (EVar "o"))) (arm PWild () (EVar "OriginUnresolved"))))
(DFunDef false "headOrigin" (PWild PWild (PVar "o")) (EVar "o"))
(DTypeSig false "stampBody" (TyFun (TyCon "StampEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "stampBody" ((PVar "env") (PList) (PVar "body")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "body")))
(DFunDef false "stampBody" ((PVar "env") (PCons (PVar "p") (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EVar "stampBody") (EApp (EApp (EVar "insertPat") (EVar "p")) (EVar "env"))) (EVar "rest")) (EVar "body")))
(DTypeSig false "letBinders" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "BinderId")))))
(DFunDef false "letBinders" ((PVar "binds")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "letBindName") (EVar "b")) (EApp (EVar "letBindBinderId") (EVar "b"))))) (EVar "binds")))
(DTypeSig false "letBindBinderId" (TyFun (TyCon "LetBind") (TyCon "BinderId")))
(DFunDef false "letBindBinderId" ((PCon "LetBind" PWild PWild PWild (PVar "b"))) (EVar "b"))
(DTypeSig false "propParamBinder" (TyFun (TyCon "PropParam") (TyTuple (TyCon "String") (TyCon "BinderId"))))
(DFunDef false "propParamBinder" ((PCon "PropParam" (PVar "x") PWild (PVar "b") PWild)) (ETuple (EVar "x") (EVar "b")))
(DTypeSig false "topBinderNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topBinderNames" ((PList)) (EListLit))
(DFunDef false "topBinderNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "topBinderNames") (EVar "rest"))))
(DFunDef false "topBinderNames" ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds")) (EApp (EVar "topBinderNames") (EVar "rest"))))
(DFunDef false "topBinderNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "topBinderNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "topBinderNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "topBinderNames") (EVar "rest")))
(DTypeSig false "stampExpr" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "stampExpr" (PWild (PAs "e" (POr (PCon "ELit" PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild)))) (EVar "e"))
(DFunDef false "stampExpr" ((PVar "env") (PAs "e" (PCon "EVar" (PVar "n")))) (EMatch (EApp (EApp (EVar "stampLookup") (EVar "n")) (EVar "env")) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "ERef") (EVar "n")) (EVar "r"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "f"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "x"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "ELam") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPat") (EVar "env"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "env")) (EVar "pats")) (EVar "body"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ELet" (PVar "m") (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stampLet") (EVar "env")) (EVar "m")) (EVar "isRec")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "stampLetGroup") (EVar "env")) (EVar "binds")) (EVar "body")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EApp (EApp (EVar "EMatch") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampArm") (EVar "env"))) (EVar "arms"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EApp (EApp (EApp (EVar "EIf") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "c"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "t"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "el"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "a"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "b"))) (EVar "r")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EUnOp" (PVar "op") (PVar "a") (PVar "r"))) (EApp (EApp (EApp (EVar "EUnOp") (EVar "op")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "a"))) (EVar "r")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EInfix" (PVar "op") (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "a"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "b"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EFieldAccess" (PVar "e0") (PVar "f") (PVar "r"))) (EApp (EApp (EApp (EVar "EFieldAccess") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EVar "f")) (EVar "r")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ETuple" (PVar "es"))) (EApp (EVar "ETuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EListLit" (PVar "es"))) (EApp (EVar "EListLit") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "EArrayLit") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "ERangeList") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "ERangeArray") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "ESlice") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "hi"))) (EVar "incl")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EApp (EApp (EVar "EIndex") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "i"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EAnnot") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EVar "t")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))) (EVar "t")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EVar "stampStmts") (EVar "env")) (EVar "stmts"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "EDo") (EVar "d")) (EApp (EApp (EVar "stampStmts") (EVar "env")) (EVar "stmts"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "EStringInterp") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampInterp") (EVar "env"))) (EVar "parts"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EGuards" (PVar "arms"))) (EApp (EVar "EGuards") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampGuardArm") (EVar "env"))) (EVar "arms"))))
(DFunDef false "stampExpr" ((PAs "env" (PCon "StampEnv" PWild (PVar "heads") PWild PWild)) (PAs "e" (POr (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild)))) (EApp (EApp (EApp (EVar "fillRecordNode") (EApp (EVar "headOrigin") (EVar "heads"))) (EApp (EVar "stampExpr") (EVar "env"))) (EVar "e")))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "EMapLit") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampKv") (EVar "env"))) (EVar "kvs"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "ESetLit") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EAsPat" (PVar "x") (PVar "e0"))) (EApp (EApp (EVar "EAsPat") (EVar "x")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e0"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EOrPat" (PVar "es"))) (EApp (EVar "EOrPat") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampExpr") (EVar "env"))) (EVar "es"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ESection" (PVar "s"))) (EApp (EVar "ESection") (EApp (EApp (EVar "stampSection") (EVar "env")) (EVar "s"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))))
(DFunDef false "stampExpr" ((PVar "env") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))))
(DTypeSig false "stampLet" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Loc") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr"))))))))
(DFunDef false "stampLet" ((PVar "env") (PVar "m") (PCon "True") (PCon "PVar" (PVar "f") (PVar "fl") (PVar "bid")) (PVar "e1") (PVar "e2")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertBinders") (EListLit (ETuple (EVar "f") (EVar "bid")))) (EVar "env"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "True")) (EApp (EApp (EApp (EVar "PVar") (EVar "f")) (EVar "fl")) (EVar "bid"))) (EApp (EApp (EVar "stampExpr") (EVar "inner")) (EVar "e1"))) (EApp (EApp (EVar "stampExpr") (EVar "inner")) (EVar "e2"))))))
(DFunDef false "stampLet" ((PVar "env") (PVar "m") (PVar "isRec") (PVar "pat") (PVar "e1") (PVar "e2")) (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "isRec")) (EApp (EApp (EVar "stampPat") (EVar "env")) (EVar "pat"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e1"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "env")) (EListLit (EVar "pat"))) (EVar "e2"))))
(DTypeSig false "stampLetGroup" (TyFun (TyCon "StampEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "stampLetGroup" ((PVar "env") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "groupScope") (EApp (EApp (EVar "insertBinders") (EApp (EVar "letBinders") (EVar "binds"))) (EVar "env"))) (DoExpr (EApp (EApp (EVar "ELetGroup") (EApp (EVar "orderLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampLetBind") (EVar "groupScope"))) (EVar "binds")))) (EApp (EApp (EVar "stampExpr") (EVar "groupScope")) (EVar "body"))))))
(DTypeSig false "stampLetBind" (TyFun (TyCon "StampEnv") (TyFun (TyCon "LetBind") (TyCon "LetBind"))))
(DFunDef false "stampLetBind" ((PVar "groupScope") (PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampClause") (EVar "groupScope"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "stampClause" (TyFun (TyCon "StampEnv") (TyFun (TyCon "FunClause") (TyCon "FunClause"))))
(DFunDef false "stampClause" ((PVar "groupScope") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "FunClause") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPat") (EVar "groupScope"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "groupScope")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "stampArm" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Arm") (TyCon "Arm"))))
(DFunDef false "stampArm" ((PVar "env") (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PVar "scope0") (EApp (EApp (EVar "insertPat") (EVar "pat")) (EVar "env"))) (DoLet false false (PTuple (PVar "gs2") (PVar "scope2")) (EApp (EApp (EVar "stampGuards") (EVar "scope0")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EApp (EApp (EVar "stampPat") (EVar "env")) (EVar "pat"))) (EVar "gs2")) (EApp (EApp (EVar "stampExpr") (EVar "scope2")) (EVar "body"))))))
(DTypeSig false "stampGuards" (TyFun (TyCon "StampEnv") (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyTuple (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "StampEnv")))))
(DFunDef false "stampGuards" ((PVar "scope") (PList)) (ETuple (EListLit) (EVar "scope")))
(DFunDef false "stampGuards" ((PVar "scope") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "scope2")) (EApp (EApp (EVar "stampGuards") (EVar "scope")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "GBool") (EApp (EApp (EVar "stampExpr") (EVar "scope")) (EVar "e"))) (EVar "rest2")) (EVar "scope2")))))
(DFunDef false "stampGuards" ((PVar "scope") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "e2") (EApp (EApp (EVar "stampExpr") (EVar "scope")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "scope2")) (EApp (EApp (EVar "stampGuards") (EApp (EApp (EVar "insertPat") (EVar "p")) (EVar "scope"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "GBind") (EApp (EApp (EVar "stampPat") (EVar "scope")) (EVar "p"))) (EVar "e2")) (EVar "rest2")) (EVar "scope2")))))
(DTypeSig false "stampGuardArm" (TyFun (TyCon "StampEnv") (TyFun (TyCon "GuardArm") (TyCon "GuardArm"))))
(DFunDef false "stampGuardArm" ((PVar "env") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "gs2") (PVar "scope2")) (EApp (EApp (EVar "stampGuards") (EVar "env")) (EVar "gs"))) (DoExpr (EApp (EApp (EVar "GuardArm") (EVar "gs2")) (EApp (EApp (EVar "stampExpr") (EVar "scope2")) (EVar "body"))))))
(DTypeSig false "stampStmts" (TyFun (TyCon "StampEnv") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "DoStmt")))))
(DFunDef false "stampStmts" (PWild (PList)) (EListLit))
(DFunDef false "stampStmts" ((PVar "env") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "DoExpr") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EApp (EApp (EVar "stampStmts") (EVar "env")) (EVar "rest"))))
(DFunDef false "stampStmts" ((PVar "env") (PCons (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "insertPat") (EVar "p")) (EVar "env"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EApp (EApp (EVar "stampPat") (EVar "env")) (EVar "p"))) (EApp (EApp (EVar "stampExpr") (EIf (EVar "r") (EVar "inner") (EVar "env"))) (EVar "e"))) (EVar "site")) (EApp (EApp (EVar "stampStmts") (EVar "inner")) (EVar "rest"))))))
(DFunDef false "stampStmts" ((PVar "env") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "DoBind") (EApp (EApp (EVar "stampPat") (EVar "env")) (EVar "p"))) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EApp (EApp (EVar "stampStmts") (EApp (EApp (EVar "insertPat") (EVar "p")) (EVar "env"))) (EVar "rest"))))
(DFunDef false "stampStmts" ((PVar "env") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "DoAssign") (EVar "x")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EApp (EApp (EVar "stampStmts") (EVar "env")) (EVar "rest"))))
(DTypeSig false "stampInterp" (TyFun (TyCon "StampEnv") (TyFun (TyCon "InterpPart") (TyCon "InterpPart"))))
(DFunDef false "stampInterp" (PWild (PAs "p" (PCon "InterpStr" PWild))) (EVar "p"))
(DFunDef false "stampInterp" ((PVar "env") (PCon "InterpExpr" (PVar "e"))) (EApp (EVar "InterpExpr") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))))
(DTypeSig false "stampKv" (TyFun (TyCon "StampEnv") (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "stampKv" ((PVar "env") (PTuple (PVar "k") (PVar "v"))) (ETuple (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "k")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "v"))))
(DTypeSig false "stampSection" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Section") (TyCon "Section"))))
(DFunDef false "stampSection" (PWild (PAs "sec" (PCon "SecBare" PWild PWild))) (EVar "sec"))
(DFunDef false "stampSection" ((PVar "env") (PCon "SecRight" (PVar "op") (PVar "e") (PVar "at"))) (EApp (EApp (EApp (EVar "SecRight") (EVar "op")) (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EVar "at")))
(DFunDef false "stampSection" ((PVar "env") (PCon "SecLeft" (PVar "e") (PVar "op") (PVar "at"))) (EApp (EApp (EApp (EVar "SecLeft") (EApp (EApp (EVar "stampExpr") (EVar "env")) (EVar "e"))) (EVar "op")) (EVar "at")))
(DTypeSig false "stampDecl" (TyFun (TyCon "StampEnv") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DFunDef" (PVar "p") (PVar "n") (PVar "pats") (PVar "body") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "p")) (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPat") (EVar "top"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "top")) (EVar "pats")) (EVar "body"))) (EVar "site")) (EVar "bid")))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DProp" (PVar "p") (PVar "n") (PVar "params") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "p")) (EVar "n")) (EVar "params")) (EVar "loc")) (EApp (EApp (EVar "stampExpr") (EApp (EApp (EVar "insertBinders") (EApp (EApp (EMethodRef "map") (EVar "propParamBinder")) (EVar "params"))) (EVar "top"))) (EVar "body"))))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DTest" (PVar "p") (PVar "n") (PVar "loc") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "p")) (EVar "n")) (EVar "loc")) (EApp (EApp (EVar "stampExpr") (EVar "top")) (EVar "body"))))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DLetGroup" (PVar "p") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "p")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampLetBind") (EVar "top"))) (EVar "binds"))))
(DFunDef false "stampDecl" ((PVar "top") (PAs "d" (PRec "DInterface" ((rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EApp (EMethodRef "map") (EApp (EVar "stampIfaceMethod") (EVar "top"))) (EVar "methods"))))))
(DFunDef false "stampDecl" ((PVar "top") (PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EApp (EMethodRef "map") (EApp (EVar "stampImplMethod") (EVar "top"))) (EVar "methods"))))))
(DFunDef false "stampDecl" ((PVar "top") (PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "stampDecl") (EVar "top")) (EVar "inner"))))
(DFunDef false "stampDecl" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d"))
(DTypeSig false "stampIfaceMethod" (TyFun (TyCon "StampEnv") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "stampIfaceMethod" (PWild (PCon "IfaceMethod" (PVar "nm") (PVar "ty") (PCon "None") (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "nm")) (EVar "ty")) (EVar "None")) (EVar "mloc")))
(DFunDef false "stampIfaceMethod" ((PVar "top") (PCon "IfaceMethod" (PVar "nm") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "nm")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampClause") (EVar "top"))) (EVar "clauses"))))) (EVar "mloc")))
(DTypeSig false "stampImplMethod" (TyFun (TyCon "StampEnv") (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod"))))
(DFunDef false "stampImplMethod" ((PVar "top") (PCon "ImplMethod" (PVar "nm") (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "nm")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampPat") (EVar "top"))) (EVar "pats"))) (EApp (EApp (EApp (EVar "stampBody") (EVar "top")) (EVar "pats")) (EVar "body"))))
(DTypeSig true "stampTopScope" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "stampTopScope" ((PVar "mid") (PVar "decls")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "typecheck.module")))) (DoLet false false (PTuple (PVar "ids") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EVar "mintTop") (EApp (EVar "OriginModule") (EVar "mid"))) (ELit (LInt 1))) (EApp (EVar "topBinderNames") (EVar "decls"))) (EListLit)) (EVar "omEmpty"))) (DoExpr (ETuple (EVar "scope") (EApp (EVar "reverseL") (EVar "ids"))))))
(DTypeSig false "mintTop" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "OrdMap") (TyCon "NameRef")))))))))
(DFunDef false "mintTop" (PWild PWild (PList) (PVar "ids") (PVar "scope")) (ETuple (EVar "ids") (EVar "scope")))
(DFunDef false "mintTop" ((PVar "origin") (PVar "i") (PCons (PVar "n") (PVar "rest")) (PVar "ids") (PVar "scope")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "scope")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "mintTop") (EVar "origin")) (EVar "i")) (EVar "rest")) (EVar "ids")) (EVar "scope"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EVar "origin")) (EVar "n")) (arm (PCon "Some" (PVar "ident")) () (EApp (EApp (EApp (EApp (EApp (EVar "mintTop") (EVar "origin")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (ETuple (EVar "n") (EVar "i")) (EVar "ids"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "Global") (EVar "ident"))) (EVar "scope")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "mintTop") (EVar "origin")) (EVar "i")) (EVar "rest")) (EVar "ids")) (EVar "scope")))))))
(DTypeSig true "stampDeclWith" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyFun (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "stampDeclWith" ((PVar "reference") (PVar "heads") (PVar "top") (PVar "d")) (EApp (EApp (EVar "stampDecl") (EApp (EApp (EApp (EApp (EVar "StampEnv") (EVar "reference")) (EVar "heads")) (EVar "top")) (EVar "omEmpty"))) (EVar "d")))
