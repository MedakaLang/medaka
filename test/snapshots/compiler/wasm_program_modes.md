# META
source_lines=226
stages=DESUGAR,MARK
# SOURCE
-- Which representations a program uses at all: strings, closures, heap data.

import frontend.runtime_constructors.{
  RuntimeOwner(..), namedRuntimeCtor, runtimeCtorFact
}
import frontend.ast.{Lit(..), Addr(..)}
import ir.core_ir.{
  CBind(..), CClause(..), CExpr(..), CField(..), CGuard(..), CStmt(..), CArm(..)
}
import ir.extern_types.{ExternDeclFact(..)}
import ir.extern_lower.{externRuntimeKey}
import backend.extern_catalog.{WasmFamily(..), wasmFamily}
import backend.trmc_analysis.{clauseBodyOf, flattenApp}
import backend.emit_support.{appParts, isExactCall}
import ir.core_walk as CW
import support.ordmap.{OrdMap, omHasKey}
import support.util.{anyList, isNonEmptyL, lookupAssoc}
import backend.wasm_core_shapes.{multiOrPatternClauses}
import backend.wasm_scope.{Env, envEmpty, envExtendUnstamped, envHas}

-- ── W6: does the program use strings? ────────────────────────────────────────
-- True if any body contains a String/Char literal, or applies an extern whose
-- catalog wasm family is `WasmStr` (intToString/putStrLn/stringConcat/…).  Any of
-- these forces the §3.3 $str rep + the byte-write runtime + ref-mode.  Detected
-- structurally over every clause body.
-- Local spellings retain legacy mode eligibility; extern binding uses facts.
export
programUsesStr : OrdMap ExternDeclFact -> List CBind -> Bool
programUsesStr facts groups = anyList (bindUsesStr facts) groups

bindUsesStr : OrdMap ExternDeclFact -> CBind -> Bool
bindUsesStr facts (CBind _ clauses _ _) =
  anyList (c => exprUsesStr facts (clauseBodyOf c)) clauses

exprUsesStr : OrdMap ExternDeclFact -> CExpr -> Bool
exprUsesStr _ (CLit (LString _)) = True
exprUsesStr _ (CLit (LChar _)) = True
exprUsesStr _ (CLit _) = False
exprUsesStr facts (CVar symbol AGlobal) =
  isStrModeNameW symbol
    || (match externRuntimeKey facts symbol
      Some key => isStrModeNameW key
      None => False)
exprUsesStr _ (CVar symbol _) = isStrModeNameW symbol
exprUsesStr facts (app@(CApp _ _ _)) =
  let (hd, args) = flattenApp app []
  exprUsesStr facts hd || anyList (exprUsesStr facts) args
exprUsesStr facts (CLam _ b) = exprUsesStr facts b
exprUsesStr facts (CBinPrim _ l r _ _) =
  exprUsesStr facts l || exprUsesStr facts r
exprUsesStr facts (CUnOp _ x _ _) = exprUsesStr facts x
exprUsesStr facts (CIf c t f) =
  exprUsesStr facts c || exprUsesStr facts t || exprUsesStr facts f
exprUsesStr facts (CLet _ _ a b) = exprUsesStr facts a || exprUsesStr facts b
exprUsesStr facts (CBlock stmts) =
  anyList (s => exprUsesStr facts (CW.stmtExpr s)) stmts
exprUsesStr facts (CDecision scrut arms _) =
  exprUsesStr facts scrut || armsUseStr facts arms
exprUsesStr facts (CMatch scrut arms) =
  exprUsesStr facts scrut || armsUseStr facts arms
exprUsesStr facts (CTuple es) = anyList (exprUsesStr facts) es
exprUsesStr facts (CList es) = anyList (exprUsesStr facts) es
exprUsesStr facts (CArray es) = anyList (exprUsesStr facts) es
exprUsesStr facts (CRecord _ fields) = anyList (fieldUsesStr facts) fields
exprUsesStr facts (CFieldAccess ex _ _ _) = exprUsesStr facts ex
exprUsesStr facts (CRecordUpdate _ base fields) =
  exprUsesStr facts base || anyList (fieldUsesStr facts) fields
exprUsesStr facts (CVariantUpdate _ base fields) =
  exprUsesStr facts base || anyList (fieldUsesStr facts) fields
exprUsesStr facts (CRangeList lo hi _) =
  exprUsesStr facts lo || exprUsesStr facts hi
exprUsesStr facts (CRangeArray lo hi _) =
  exprUsesStr facts lo || exprUsesStr facts hi
-- A where-bound helper alone keeps a program in the legacy scalar mode
-- (pinned by wasm_demand_test); evidence nodes hold no expressions.
exprUsesStr _ (CLetGroup _ _ | CMethod _ _ | CDict _ _) = False
exprUsesStr facts (CStatic e) = exprUsesStr facts e

fieldUsesStr : OrdMap ExternDeclFact -> CField -> Bool
fieldUsesStr facts (CField _ _ e) = exprUsesStr facts e

armsUseStr : OrdMap ExternDeclFact -> List CArm -> Bool
armsUseStr facts arms =
  anyList (exprUsesStr facts) (flatMap CW.armChildren arms)

isStrModeNameW : String -> Bool
isStrModeNameW name = match wasmFamily name
  Some WasmStr => True
  _ => False

export
bindUsesClosures : OrdMap Unit -> List (String, Int) -> CBind -> Bool
bindUsesClosures fnNames ctorArs (CBind _ clauses _ _) =
  multiOrPatternClauses clauses
    || anyList (clauseUsesClosures fnNames ctorArs) clauses

clauseUsesClosures : OrdMap Unit -> List (String, Int) -> CClause -> Bool
clauseUsesClosures fnNames ctorArs (CClause pats body) =
  exprUsesClosures
    fnNames
    ctorArs
    (envExtendUnstamped (flatMap CW.patBinders pats) envEmpty)
    body

-- a CLam anywhere; an application whose head is not a saturated known-fn/ctor call;
-- a bare CVar referencing a top-level fn in NON-call (value) position.
-- `locals` = the in-scope LOCALLY-BOUND names (clause params, let/lambda binders).
-- A CVar matching a local SHADOWS any same-named top-level fn / ctor, so applying it
-- is an INDIRECT (closure) call — the analysis MUST agree with emitAppRef/emitTailCallW's
-- `envHas f0 env`-first guard, else a shadowing-local call (`applyEq eq x y = eq x y`
-- with a top-level `eq` in scope) is mis-judged "saturated direct call, no closure" and
-- the closure types are never emitted though emit uses them (parse/validate failure).
exprUsesClosures : OrdMap Unit -> List (String, Int) -> Env -> CExpr -> Bool
exprUsesClosures fnNames ctorArs locals0 app0 = go locals0 app0
  where
    go _locals (CLam _ _) = True
    go locals (app@(CApp _ _ _)) = appUsesClosures fnNames ctorArs locals app
    go locals (CVar x _) = not (envHas x locals) && omHasKey x fnNames
    go _locals (CLit _) = False
    go locals (CStatic e) = go locals e
    go locals (CBinPrim _ l r _ _) = go locals l || go locals r
    go locals (CUnOp _ x _ _) = go locals x
    go locals (CIf c t f) = go locals c || go locals t || go locals f
    go locals (CLet _ pat a b) =
      go locals a || go (envExtendUnstamped (CW.patBinders pat) locals) b
    go locals (CBlock stmts) = blockUsesClosures fnNames ctorArs locals stmts
    go locals (CDecision scrut arms _) =
      go locals scrut || anyList (armUsesClosures fnNames ctorArs locals) arms
    go locals (CMatch scrut arms) =
      go locals scrut || anyList (armUsesClosures fnNames ctorArs locals) arms
    go _locals (CLetGroup _ _ | CTuple _ | CList _ | CArray _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
      False

-- A guard is scanned as the body is; a `Pat <- e` guard's binders are in scope in the
-- guards after it and the body.
armUsesClosures : OrdMap Unit -> List (String, Int) -> Env -> CArm -> Bool
armUsesClosures fnNames ctorArs locals arm = match arm
  CArm _ guards body => go locals guards (Some body)
  CArmAlt _ guards _ => go locals guards None
  where
    uses env e = exprUsesClosures fnNames ctorArs env e
    go env [] body = any (uses env) body
    go env ((CGBool e) :: rest) body = uses env e || go env rest body
    go env ((CGBind p e) :: rest) body =
      uses env e || go (envExtendUnstamped (CW.patBinders p) env) rest body

-- thread let-bound names through a block so a later statement's shadowing local is seen.
blockUsesClosures : OrdMap Unit ->
  List (String, Int) ->
  Env ->
  List CStmt ->
  Bool
blockUsesClosures fnNames ctorArs locals0 xs0 = go locals0 xs0
  where
    go _ [] = False
    go locals ((CSLet _ pat e) :: rest) =
      exprUsesClosures fnNames ctorArs locals e
        || go (envExtendUnstamped (CW.patBinders pat) locals) rest
    go locals ((CSExpr e) :: rest) =
      exprUsesClosures fnNames ctorArs locals e || go locals rest
    go locals ((CSAssign _ e) :: rest) =
      exprUsesClosures fnNames ctorArs locals e || go locals rest

-- an application uses closures unless it is a saturated direct call to a known
-- top-level fn (exact arity) or a ctor application.  Over/under application of a
-- known fn, or a non-variable / non-fn / non-ctor head, is a closure use.  The args
-- are also scanned (a saturated call passing a lambda is still a closure use).
export
appUsesClosures : OrdMap Unit -> List (String, Int) -> Env -> CExpr -> Bool
appUsesClosures fnNames ctorArs locals app =
  let (hd, args, mode) = appParts app
  let argsClos = anyList (exprUsesClosures fnNames ctorArs locals) args
  match hd
    CVar f _ =>
      if envHas f locals then
        True  -- a shadowing local/param head → indirect (closure) call
      else if omHasKey f fnNames then
        not (isExactCall mode) || argsClos
      else if isSome (lookupAssoc f ctorArs) || isReservedCtor f then
        argsClos
      else
        True  -- a local/param/let-bound head → an indirect (closure) call
    _ => True

-- a program uses ADTs if it has any user constructor (the ctor table is non-empty
-- once a `data` decl exists) OR any `CDecision` in any body.  The reserved
-- Option/Result/Ordering ctors only enter the table when actually used, and a
-- bare scalar program (the W2 corpus) has an empty ctor table + no CDecision.
export
programUsesAdt : List CBind -> List (String, Int) -> Bool
programUsesAdt groups ctorArs =
  isNonEmptyL ctorArs
    || anyList
      ((CBind _ clauses _ _) =>
        anyList (c => exprHasDecision (clauseBodyOf c)) clauses)
      groups

exprHasDecision : CExpr -> Bool
exprHasDecision (CDecision _ _ _) = True
exprHasDecision (CMatch _ _) = True
exprHasDecision (CIf c t f) =
  exprHasDecision c || exprHasDecision t || exprHasDecision f
exprHasDecision (CLet _ _ a b) = exprHasDecision a || exprHasDecision b
exprHasDecision (CBinPrim _ a b _ _) = exprHasDecision a || exprHasDecision b
exprHasDecision (CUnOp _ a _ _) = exprHasDecision a
exprHasDecision (CStatic a) = exprHasDecision a
exprHasDecision (CApp f args _) =
  exprHasDecision f || anyList exprHasDecision args
exprHasDecision (CBlock stmts) = anyList stmtHasDecision stmts
exprHasDecision (CLit _ | CVar _ _ | CLam _ _ | CLetGroup _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
  False

stmtHasDecision : CStmt -> Bool
stmtHasDecision (CSExpr e) = exprHasDecision e
stmtHasDecision (CSLet _ _ e) = exprHasDecision e
stmtHasDecision _ = False

export
isReservedCtor : String -> Bool
isReservedCtor n = match namedRuntimeCtor n
  Some ctor => match (runtimeCtorFact ctor).owner
    RuntimeOption => True
    RuntimeResult => True
    RuntimeOrdering => True
    _ => False
  None => False
# DESUGAR
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Addr" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CArm" true))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmFamily" true) (mem "wasmFamily" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "clauseBodyOf" false) (mem "flattenApp" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "isExactCall" false))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "isNonEmptyL" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "multiOrPatternClauses" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "envEmpty" false) (mem "envExtendUnstamped" false) (mem "envHas" false))))
(DTypeSig true "programUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool"))))
(DFunDef false "programUsesStr" ((PVar "facts") (PVar "groups")) (EApp (EApp (EVar "anyList") (EApp (EVar "bindUsesStr") (EVar "facts"))) (EVar "groups")))
(DTypeSig false "bindUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CBind") (TyCon "Bool"))))
(DFunDef false "bindUsesStr" ((PVar "facts") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "exprUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" (PCon "LString" PWild))) (EVar "True"))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" (PCon "LChar" PWild))) (EVar "True"))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" PWild)) (EVar "False"))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CVar" (PVar "symbol") (PCon "AGlobal"))) (EBinOp "||" (EApp (EVar "isStrModeNameW") (EVar "symbol")) (EMatch (EApp (EApp (EVar "externRuntimeKey") (EVar "facts")) (EVar "symbol")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "isStrModeNameW") (EVar "key"))) (arm (PCon "None") () (EVar "False")))))
(DFunDef false "exprUsesStr" (PWild (PCon "CVar" (PVar "symbol") PWild)) (EApp (EVar "isStrModeNameW") (EVar "symbol")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hd")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "args"))))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CLam" PWild (PVar "b"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "b")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "l")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "r"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "x")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "c")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "t"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "f"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CLet" PWild PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "a")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "b"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EApp (EVar "CW.stmtExpr") (EVar "s"))))) (EVar "stmts")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "scrut")) (EApp (EApp (EVar "armsUseStr") (EVar "facts")) (EVar "arms"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "scrut")) (EApp (EApp (EVar "armsUseStr") (EVar "facts")) (EVar "arms"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "ex")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "base")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "base")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "lo")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hi"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "lo")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hi"))))
(DFunDef false "exprUsesStr" (PWild (POr (PCon "CLetGroup" PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "e")))
(DTypeSig false "fieldUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CField") (TyCon "Bool"))))
(DFunDef false "fieldUsesStr" ((PVar "facts") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "e")))
(DTypeSig false "armsUseStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "armsUseStr" ((PVar "facts") (PVar "arms")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EApp (EApp (EVar "flatMap") (EVar "CW.armChildren")) (EVar "arms"))))
(DTypeSig false "isStrModeNameW" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStrModeNameW" ((PVar "name")) (EMatch (EApp (EVar "wasmFamily") (EVar "name")) (arm (PCon "Some" (PCon "WasmStr")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "bindUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "bindUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "clauseUsesClosures") (EVar "fnNames")) (EVar "ctorArs"))) (EVar "clauses"))))
(DTypeSig false "clauseUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "CClause") (TyCon "Bool")))))
(DFunDef false "clauseUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EApp (EApp (EVar "envExtendUnstamped") (EApp (EApp (EVar "flatMap") (EVar "CW.patBinders")) (EVar "pats"))) (EVar "envEmpty"))) (EVar "body")))
(DTypeSig false "exprUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "exprUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals0") (PVar "app0")) (ELetGroup ((lgb "go" (clause ((PVar "_locals") (PCon "CLam" PWild PWild)) (EVar "True")) (clause ((PVar "locals") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EApp (EApp (EVar "appUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "app"))) (clause ((PVar "locals") (PCon "CVar" (PVar "x") PWild)) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "locals"))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "fnNames")))) (clause ((PVar "_locals") (PCon "CLit" PWild)) (EVar "False")) (clause ((PVar "locals") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "e"))) (clause ((PVar "locals") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "l")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "r")))) (clause ((PVar "locals") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "x"))) (clause ((PVar "locals") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "c")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "t"))) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "f")))) (clause ((PVar "locals") (PCon "CLet" PWild (PVar "pat") (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "a")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "pat"))) (EVar "locals"))) (EVar "b")))) (clause ((PVar "locals") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "blockUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "stmts"))) (clause ((PVar "locals") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "scrut")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "armUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "arms")))) (clause ((PVar "locals") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "scrut")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "armUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "arms")))) (clause ((PVar "_locals") (POr (PCon "CLetGroup" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False")))) (EApp (EApp (EVar "go") (EVar "locals0")) (EVar "app0"))))
(DTypeSig false "armUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CArm") (TyCon "Bool"))))))
(DFunDef false "armUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals") (PVar "arm")) (ELetGroup ((lgb "uses" (clause ((PVar "env") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "env")) (EVar "e")))) (lgb "go" (clause ((PVar "env") (PList) (PVar "body")) (EApp (EApp (EVar "any") (EApp (EVar "uses") (EVar "env"))) (EVar "body"))) (clause ((PVar "env") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "||" (EApp (EApp (EVar "uses") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")) (EVar "body")))) (clause ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "||" (EApp (EApp (EVar "uses") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "p"))) (EVar "env"))) (EVar "rest")) (EVar "body")))))) (EMatch (EVar "arm") (arm (PCon "CArm" PWild (PVar "guards") (PVar "body")) () (EApp (EApp (EApp (EVar "go") (EVar "locals")) (EVar "guards")) (EApp (EVar "Some") (EVar "body")))) (arm (PCon "CArmAlt" PWild (PVar "guards") PWild) () (EApp (EApp (EApp (EVar "go") (EVar "locals")) (EVar "guards")) (EVar "None"))))))
(DTypeSig false "blockUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool"))))))
(DFunDef false "blockUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "locals") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "pat"))) (EVar "locals"))) (EVar "rest")))) (clause ((PVar "locals") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "rest")))) (clause ((PVar "locals") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "locals0")) (EVar "xs0"))))
(DTypeSig true "appUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "appUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoLet false false (PVar "argsClos") (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "args"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f") PWild) () (EIf (EApp (EApp (EVar "envHas") (EVar "f")) (EVar "locals")) (EVar "True") (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "fnNames")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isExactCall") (EVar "mode"))) (EVar "argsClos")) (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "f")) (EVar "ctorArs"))) (EApp (EVar "isReservedCtor") (EVar "f"))) (EVar "argsClos") (EVar "True"))))) (arm PWild () (EVar "True"))))))
(DTypeSig true "programUsesAdt" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Bool"))))
(DFunDef false "programUsesAdt" ((PVar "groups") (PVar "ctorArs")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "ctorArs")) (EApp (EApp (EVar "anyList") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EVar "exprHasDecision") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))) (EVar "groups"))))
(DTypeSig false "exprHasDecision" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "exprHasDecision" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "exprHasDecision" ((PCon "CMatch" PWild PWild)) (EVar "True"))
(DFunDef false "exprHasDecision" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "c")) (EApp (EVar "exprHasDecision") (EVar "t"))) (EApp (EVar "exprHasDecision") (EVar "f"))))
(DFunDef false "exprHasDecision" ((PCon "CLet" PWild PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "a")) (EApp (EVar "exprHasDecision") (EVar "b"))))
(DFunDef false "exprHasDecision" ((PCon "CBinPrim" PWild (PVar "a") (PVar "b") PWild PWild)) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "a")) (EApp (EVar "exprHasDecision") (EVar "b"))))
(DFunDef false "exprHasDecision" ((PCon "CUnOp" PWild (PVar "a") PWild PWild)) (EApp (EVar "exprHasDecision") (EVar "a")))
(DFunDef false "exprHasDecision" ((PCon "CStatic" (PVar "a"))) (EApp (EVar "exprHasDecision") (EVar "a")))
(DFunDef false "exprHasDecision" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "f")) (EApp (EApp (EVar "anyList") (EVar "exprHasDecision")) (EVar "args"))))
(DFunDef false "exprHasDecision" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EVar "stmtHasDecision")) (EVar "stmts")))
(DFunDef false "exprHasDecision" ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "stmtHasDecision" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtHasDecision" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "exprHasDecision") (EVar "e")))
(DFunDef false "stmtHasDecision" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "exprHasDecision") (EVar "e")))
(DFunDef false "stmtHasDecision" (PWild) (EVar "False"))
(DTypeSig true "isReservedCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isReservedCtor" ((PVar "n")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "n")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "ctor")) "owner") (arm (PCon "RuntimeOption") () (EVar "True")) (arm (PCon "RuntimeResult") () (EVar "True")) (arm (PCon "RuntimeOrdering") () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
# MARK
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeOwner" true) (mem "namedRuntimeCtor" false) (mem "runtimeCtorFact" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Addr" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CArm" true))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" true))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmFamily" true) (mem "wasmFamily" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "clauseBodyOf" false) (mem "flattenApp" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "isExactCall" false))))
(DUse false (UseAlias ("ir" "core_walk") "CW"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "isNonEmptyL" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "multiOrPatternClauses" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false) (mem "envEmpty" false) (mem "envExtendUnstamped" false) (mem "envHas" false))))
(DTypeSig true "programUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Bool"))))
(DFunDef false "programUsesStr" ((PVar "facts") (PVar "groups")) (EApp (EApp (EVar "anyList") (EApp (EVar "bindUsesStr") (EVar "facts"))) (EVar "groups")))
(DTypeSig false "bindUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CBind") (TyCon "Bool"))))
(DFunDef false "bindUsesStr" ((PVar "facts") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))
(DTypeSig false "exprUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" (PCon "LString" PWild))) (EVar "True"))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" (PCon "LChar" PWild))) (EVar "True"))
(DFunDef false "exprUsesStr" (PWild (PCon "CLit" PWild)) (EVar "False"))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CVar" (PVar "symbol") (PCon "AGlobal"))) (EBinOp "||" (EApp (EVar "isStrModeNameW") (EVar "symbol")) (EMatch (EApp (EApp (EVar "externRuntimeKey") (EVar "facts")) (EVar "symbol")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "isStrModeNameW") (EVar "key"))) (arm (PCon "None") () (EVar "False")))))
(DFunDef false "exprUsesStr" (PWild (PCon "CVar" (PVar "symbol") PWild)) (EApp (EVar "isStrModeNameW") (EVar "symbol")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hd")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "args"))))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CLam" PWild (PVar "b"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "b")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "l")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "r"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "x")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "c")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "t"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "f"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CLet" PWild PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "a")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "b"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EApp (EVar "CW.stmtExpr") (EVar "s"))))) (EVar "stmts")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "scrut")) (EApp (EApp (EVar "armsUseStr") (EVar "facts")) (EVar "arms"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "scrut")) (EApp (EApp (EVar "armsUseStr") (EVar "facts")) (EVar "arms"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EVar "es")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CFieldAccess" (PVar "ex") PWild PWild PWild)) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "ex")))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "base")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "fields"))) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "base")) (EApp (EApp (EVar "anyList") (EApp (EVar "fieldUsesStr") (EVar "facts"))) (EVar "fields"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "lo")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hi"))))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EBinOp "||" (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "lo")) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "hi"))))
(DFunDef false "exprUsesStr" (PWild (POr (PCon "CLetGroup" PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DFunDef false "exprUsesStr" ((PVar "facts") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "e")))
(DTypeSig false "fieldUsesStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyCon "CField") (TyCon "Bool"))))
(DFunDef false "fieldUsesStr" ((PVar "facts") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EVar "exprUsesStr") (EVar "facts")) (EVar "e")))
(DTypeSig false "armsUseStr" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "Bool"))))
(DFunDef false "armsUseStr" ((PVar "facts") (PVar "arms")) (EApp (EApp (EVar "anyList") (EApp (EVar "exprUsesStr") (EVar "facts"))) (EApp (EApp (EDictApp "flatMap") (EVar "CW.armChildren")) (EVar "arms"))))
(DTypeSig false "isStrModeNameW" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isStrModeNameW" ((PVar "name")) (EMatch (EApp (EVar "wasmFamily") (EVar "name")) (arm (PCon "Some" (PCon "WasmStr")) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "bindUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "CBind") (TyCon "Bool")))))
(DFunDef false "bindUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EBinOp "||" (EApp (EVar "multiOrPatternClauses") (EVar "clauses")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "clauseUsesClosures") (EVar "fnNames")) (EVar "ctorArs"))) (EVar "clauses"))))
(DTypeSig false "clauseUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "CClause") (TyCon "Bool")))))
(DFunDef false "clauseUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EApp (EApp (EVar "envExtendUnstamped") (EApp (EApp (EDictApp "flatMap") (EVar "CW.patBinders")) (EVar "pats"))) (EVar "envEmpty"))) (EVar "body")))
(DTypeSig false "exprUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "exprUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals0") (PVar "app0")) (ELetGroup ((lgb "go" (clause ((PVar "_locals") (PCon "CLam" PWild PWild)) (EVar "True")) (clause ((PVar "locals") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EApp (EApp (EVar "appUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "app"))) (clause ((PVar "locals") (PCon "CVar" (PVar "x") PWild)) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "locals"))) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "fnNames")))) (clause ((PVar "_locals") (PCon "CLit" PWild)) (EVar "False")) (clause ((PVar "locals") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "e"))) (clause ((PVar "locals") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "l")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "r")))) (clause ((PVar "locals") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "x"))) (clause ((PVar "locals") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "c")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "t"))) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "f")))) (clause ((PVar "locals") (PCon "CLet" PWild (PVar "pat") (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "a")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "pat"))) (EVar "locals"))) (EVar "b")))) (clause ((PVar "locals") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "blockUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "stmts"))) (clause ((PVar "locals") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "scrut")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "armUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "arms")))) (clause ((PVar "locals") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBinOp "||" (EApp (EApp (EVar "go") (EVar "locals")) (EVar "scrut")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "armUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "arms")))) (clause ((PVar "_locals") (POr (PCon "CLetGroup" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False")))) (EApp (EApp (EVar "go") (EVar "locals0")) (EVar "app0"))))
(DTypeSig false "armUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CArm") (TyCon "Bool"))))))
(DFunDef false "armUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals") (PVar "arm")) (ELetGroup ((lgb "uses" (clause ((PVar "env") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "env")) (EVar "e")))) (lgb "go" (clause ((PVar "env") (PList) (PVar "body")) (EApp (EApp (EDictApp "any") (EApp (EVar "uses") (EVar "env"))) (EVar "body"))) (clause ((PVar "env") (PCons (PCon "CGBool" (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "||" (EApp (EApp (EVar "uses") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")) (EVar "body")))) (clause ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "e")) (PVar "rest")) (PVar "body")) (EBinOp "||" (EApp (EApp (EVar "uses") (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "p"))) (EVar "env"))) (EVar "rest")) (EVar "body")))))) (EMatch (EVar "arm") (arm (PCon "CArm" PWild (PVar "guards") (PVar "body")) () (EApp (EApp (EApp (EVar "go") (EVar "locals")) (EVar "guards")) (EApp (EVar "Some") (EVar "body")))) (arm (PCon "CArmAlt" PWild (PVar "guards") PWild) () (EApp (EApp (EApp (EVar "go") (EVar "locals")) (EVar "guards")) (EVar "None"))))))
(DTypeSig false "blockUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Bool"))))))
(DFunDef false "blockUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "locals") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "envExtendUnstamped") (EApp (EVar "CW.patBinders") (EVar "pat"))) (EVar "locals"))) (EVar "rest")))) (clause ((PVar "locals") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "rest")))) (clause ((PVar "locals") (PCons (PCon "CSAssign" PWild (PVar "e")) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals")) (EVar "e")) (EApp (EApp (EVar "go") (EVar "locals")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "locals0")) (EVar "xs0"))))
(DTypeSig true "appUsesClosures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool"))))))
(DFunDef false "appUsesClosures" ((PVar "fnNames") (PVar "ctorArs") (PVar "locals") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoLet false false (PVar "argsClos") (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "exprUsesClosures") (EVar "fnNames")) (EVar "ctorArs")) (EVar "locals"))) (EVar "args"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f") PWild) () (EIf (EApp (EApp (EVar "envHas") (EVar "f")) (EVar "locals")) (EVar "True") (EIf (EApp (EApp (EVar "omHasKey") (EVar "f")) (EVar "fnNames")) (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isExactCall") (EVar "mode"))) (EVar "argsClos")) (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "f")) (EVar "ctorArs"))) (EApp (EVar "isReservedCtor") (EVar "f"))) (EVar "argsClos") (EVar "True"))))) (arm PWild () (EVar "True"))))))
(DTypeSig true "programUsesAdt" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Bool"))))
(DFunDef false "programUsesAdt" ((PVar "groups") (PVar "ctorArs")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "ctorArs")) (EApp (EApp (EVar "anyList") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EVar "exprHasDecision") (EApp (EVar "clauseBodyOf") (EVar "c"))))) (EVar "clauses")))) (EVar "groups"))))
(DTypeSig false "exprHasDecision" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "exprHasDecision" ((PCon "CDecision" PWild PWild PWild)) (EVar "True"))
(DFunDef false "exprHasDecision" ((PCon "CMatch" PWild PWild)) (EVar "True"))
(DFunDef false "exprHasDecision" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "c")) (EApp (EVar "exprHasDecision") (EVar "t"))) (EApp (EVar "exprHasDecision") (EVar "f"))))
(DFunDef false "exprHasDecision" ((PCon "CLet" PWild PWild (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "a")) (EApp (EVar "exprHasDecision") (EVar "b"))))
(DFunDef false "exprHasDecision" ((PCon "CBinPrim" PWild (PVar "a") (PVar "b") PWild PWild)) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "a")) (EApp (EVar "exprHasDecision") (EVar "b"))))
(DFunDef false "exprHasDecision" ((PCon "CUnOp" PWild (PVar "a") PWild PWild)) (EApp (EVar "exprHasDecision") (EVar "a")))
(DFunDef false "exprHasDecision" ((PCon "CStatic" (PVar "a"))) (EApp (EVar "exprHasDecision") (EVar "a")))
(DFunDef false "exprHasDecision" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "exprHasDecision") (EVar "f")) (EApp (EApp (EVar "anyList") (EVar "exprHasDecision")) (EVar "args"))))
(DFunDef false "exprHasDecision" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EVar "stmtHasDecision")) (EVar "stmts")))
(DFunDef false "exprHasDecision" ((POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "stmtHasDecision" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtHasDecision" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "exprHasDecision") (EVar "e")))
(DFunDef false "stmtHasDecision" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "exprHasDecision") (EVar "e")))
(DFunDef false "stmtHasDecision" (PWild) (EVar "False"))
(DTypeSig true "isReservedCtor" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isReservedCtor" ((PVar "n")) (EMatch (EApp (EVar "namedRuntimeCtor") (EVar "n")) (arm (PCon "Some" (PVar "ctor")) () (EMatch (EFieldAccess (EApp (EVar "runtimeCtorFact") (EVar "ctor")) "owner") (arm (PCon "RuntimeOption") () (EVar "True")) (arm (PCon "RuntimeResult") () (EVar "True")) (arm (PCon "RuntimeOrdering") () (EVar "True")) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
