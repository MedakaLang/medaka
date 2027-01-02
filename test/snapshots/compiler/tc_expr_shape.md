# META
source_lines=189
stages=DESUGAR,MARK
# SOURCE
-- What inference asks of an expression's syntax alone: whether it builds a value or ends in a
-- lambda, the head and arguments of an application, the span a report points at.  No type is
-- read here.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_term_env.{lookupLocalFlag}
import types.tc_solve.{localSourceName}
import types.tc_diag_text.{appSpineName}
import types.tc_types.{TcEnv(..)}
import frontend.ast.{Arm(..), DoStmt(..), Expr(..), Lit(..), Loc(..), Pat(..)}
import support.util.{
  anyList,
  listLen,
  splitOnChar,
}
import frontend.desugar.{exprSpanLoc}
import list.{last}

export
stmtSpanLoc : DoStmt -> Option Loc
stmtSpanLoc (DoExpr e) = exprSpanLoc e
stmtSpanLoc (DoLet _ _ _ e _) = exprSpanLoc e
stmtSpanLoc (DoAssign _ e) = exprSpanLoc e
stmtSpanLoc (DoBind _ e) = exprSpanLoc e

-- The name [base] was written as, where it is one: an occurrence of a `let`
-- carries the name the mark pass gave its binder, and a binder a pass made
-- (the shared base of a dotted update) has a `$` and is no name of the program's.
export
baseName : Expr -> Option String
baseName (EVar x | ERef x _) = writtenName x
baseName (EDictAt x _ _ | EMethodAt x _ _) = writtenName (localSourceName x)
baseName _ = None

writtenName : String -> Option String
writtenName x = match splitOnChar '$' x
  [written] if written /= "" => Some written
  _ => None

-- The name an occurrence spells, whichever form marking gave it.
export
occurrenceName : Expr -> Option String
occurrenceName (EVar x | ERef x _ | EMethodAt x _ _ | EDictAt x _ _) = Some x
occurrenceName _ = None

-- Whether [e] builds a new value: a list, a cons, a tuple, or an application,
-- whose result nothing else holds yet (a pipe is an application, a `do`
-- block the one it lowers to, and a container literal the one its pin holds).
export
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

-- The spelling of an application's head, when it is not a body-local binder.
export
calleeName : TcEnv -> Expr -> Option String
calleeName env appExpr = match appSpineName appExpr
  Some name if not (lookupLocalFlag env name) => Some name
  _ => None

-- Whether the value of [e] is one of its parts', which `endsIn` looks through [e] for.
export
takesAPartsValue : Expr -> Bool
takesAPartsValue (EIf _ _ _ | EMatch _ _) = True
takesAPartsValue (ELet _ _ _ _ _ | ELetGroup _ _ | EBlock _) = True
-- Every other form is a value of its own.
-- lint-disable-next-line rule-walker-wildcard
takesAPartsValue _ = False

-- Whether one of the parts whose value [e] takes satisfies [leaf].
export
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

-- the application spine of [e]: its head and its arguments in order, looking
-- through the location wrappers that sit between one application node and
-- the next.  A non-application returns itself with no arguments.
export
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
export
plainAppHead : Expr -> Bool
plainAppHead (ELoc _ inner) = plainAppHead inner
plainAppHead (EVar _) = True
plainAppHead (ERef _ _) = True
plainAppHead (EDictAt _ _ _) = True
plainAppHead _ = False

-- A lambda under its location wrappers, with the innermost location, its
-- parameters and its body.  A parenthesised lambda is under two: the atom's
-- and the lambda's own.  Any other argument takes the ordinary path.
export
lamUnderLoc : Expr -> Option (Option Loc, List Pat, Expr)
lamUnderLoc (ELam pats body) = Some (None, pats, body)
lamUnderLoc (ELoc l (ELam pats body)) = Some (Some l, pats, body)
lamUnderLoc (ELoc _ (inner@(ELoc _ _))) = lamUnderLoc inner
lamUnderLoc _ = None

-- The argument node of an application, when the callee's syntax is an
-- application at all; every other node is not one and has no argument to
-- abstract (the catch-all is the projection's negative answer, not an
-- unhandled constructor).
export
appArgExpr : Expr -> Option Expr
appArgExpr (ELoc _ e) = appArgExpr e
appArgExpr (EApp _ x) = Some x
appArgExpr _ = None

-- The function node, by the same reading.
export
appCalleeExpr : Expr -> Option Expr
appCalleeExpr (ELoc _ e) = appCalleeExpr e
appCalleeExpr (EApp f _) = Some f
appCalleeExpr _ = None

-- Source arity is the count of syntactic lambda parameters under the transparent
-- wrappers; every other expression is a computation that yields its value when
-- forced, so it has arity 0 even when that value turns out to be a function
-- (a conditional between two lambdas is a thunk producing a closure). The
-- catch-all is that rule, not a set of unhandled constructors.
export
sourceBindingArity : Expr -> Int
sourceBindingArity (ELoc _ expr) = sourceBindingArity expr
sourceBindingArity (EDoOrigin _ expr) = sourceBindingArity expr
sourceBindingArity (EAnnot expr _) = sourceBindingArity expr
sourceBindingArity (EHeadAnnot expr _) = sourceBindingArity expr
sourceBindingArity (ELetGroup _ expr) = sourceBindingArity expr
sourceBindingArity (ELam pats _) = listLen pats
sourceBindingArity _ = 0

export
patIsVar : Pat -> Bool
patIsVar (PVar _ _ _) = True
patIsVar _ = False

-- The parser builds an omitted `else` as a bare unit literal (`elseBranch`,
-- `compiler/frontend/parser.mdk`) and wraps every atom it reads in `ELoc`, a
-- written `()` included, so only an omitted branch arrives unwrapped.  The
-- final clause is a deliberate catch-all: the question is whether the branch is
-- exactly that one parser-built shape, and every other constructor, including
-- one added to `Expr` later, is a written branch.
export
isOmittedElse : Expr -> Bool
isOmittedElse (ELit LUnit) = True
isOmittedElse _ = False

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
# DESUGAR
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupLocalFlag" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "localSourceName" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "appSpineName" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "DoStmt" true) (mem "Expr" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "listLen" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DTypeSig true "stmtSpanLoc" (TyFun (TyCon "DoStmt") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "stmtSpanLoc" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DTypeSig true "baseName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "baseName" ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild))) (EApp (EVar "writtenName") (EVar "x")))
(DFunDef false "baseName" ((POr (PCon "EDictAt" (PVar "x") PWild PWild) (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EVar "writtenName") (EApp (EVar "localSourceName") (EVar "x"))))
(DFunDef false "baseName" (PWild) (EVar "None"))
(DTypeSig false "writtenName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "writtenName" ((PVar "x")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "x")) (arm (PList (PVar "written")) ((GBool (EBinOp "/=" (EVar "written") (ELit (LString ""))))) (EApp (EVar "Some") (EVar "written"))) (arm PWild () (EVar "None"))))
(DTypeSig true "occurrenceName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "occurrenceName" ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild) (PCon "EMethodAt" (PVar "x") PWild PWild) (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "occurrenceName" (PWild) (EVar "None"))
(DTypeSig true "buildsValue" (TyFun (TyCon "Expr") (TyCon "Bool")))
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
(DTypeSig true "calleeName" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "calleeName" ((PVar "env") (PVar "appExpr")) (EMatch (EApp (EVar "appSpineName") (EVar "appExpr")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "lookupLocalFlag") (EVar "env")) (EVar "name"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig true "takesAPartsValue" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "takesAPartsValue" ((POr (PCon "EIf" PWild PWild PWild) (PCon "EMatch" PWild PWild))) (EVar "True"))
(DFunDef false "takesAPartsValue" ((POr (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "EBlock" PWild))) (EVar "True"))
(DFunDef false "takesAPartsValue" (PWild) (EVar "False"))
(DTypeSig true "endsIn" (TyFun (TyFun (TyCon "Expr") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EIf" PWild (PVar "t") (PVar "e"))) (EBinOp "||" (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "t")) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e"))))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EMatch" PWild (PVar "arms"))) (EApp (EApp (EVar "anyList") (ELam ((PCon "Arm" PWild PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))) (EVar "arms")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELet" PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELetGroup" PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoExpr" (PVar "e"))) () (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e"))) (arm PWild () (EVar "False"))))
(DFunDef false "endsIn" ((PVar "leaf") (PVar "e")) (EApp (EVar "leaf") (EVar "e")))
(DTypeSig true "appSpineExpr" (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "appSpineExpr" ((PVar "e")) (EApp (EApp (EVar "appSpineExprGo") (EVar "e")) (EListLit)))
(DTypeSig false "appSpineExprGo" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpineExprGo" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "args")) (EApp (EApp (EVar "appSpineExprGo") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args"))))
(DFunDef false "appSpineExprGo" ((PCon "ELoc" PWild (PCon "EApp" (PVar "f") (PVar "x"))) (PVar "args")) (EApp (EApp (EVar "appSpineExprGo") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "args")))
(DFunDef false "appSpineExprGo" ((PVar "e") (PVar "args")) (ETuple (EVar "e") (EVar "args")))
(DTypeSig true "plainAppHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "plainAppHead" ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "plainAppHead") (EVar "inner")))
(DFunDef false "plainAppHead" ((PCon "EVar" PWild)) (EVar "True"))
(DFunDef false "plainAppHead" ((PCon "ERef" PWild PWild)) (EVar "True"))
(DFunDef false "plainAppHead" ((PCon "EDictAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "plainAppHead" (PWild) (EVar "False"))
(DTypeSig true "lamUnderLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))
(DFunDef false "lamUnderLoc" ((PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EVar "Some") (ETuple (EVar "None") (EVar "pats") (EVar "body"))))
(DFunDef false "lamUnderLoc" ((PCon "ELoc" (PVar "l") (PCon "ELam" (PVar "pats") (PVar "body")))) (EApp (EVar "Some") (ETuple (EApp (EVar "Some") (EVar "l")) (EVar "pats") (EVar "body"))))
(DFunDef false "lamUnderLoc" ((PCon "ELoc" PWild (PAs "inner" (PCon "ELoc" PWild PWild)))) (EApp (EVar "lamUnderLoc") (EVar "inner")))
(DFunDef false "lamUnderLoc" (PWild) (EVar "None"))
(DTypeSig true "appArgExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "appArgExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appArgExpr") (EVar "e")))
(DFunDef false "appArgExpr" ((PCon "EApp" PWild (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "appArgExpr" (PWild) (EVar "None"))
(DTypeSig true "appCalleeExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "appCalleeExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appCalleeExpr") (EVar "e")))
(DFunDef false "appCalleeExpr" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "appCalleeExpr" (PWild) (EVar "None"))
(DTypeSig true "sourceBindingArity" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "sourceBindingArity" ((PCon "ELoc" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EDoOrigin" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EAnnot" (PVar "expr") PWild)) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EHeadAnnot" (PVar "expr") PWild)) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "ELetGroup" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "ELam" (PVar "pats") PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "sourceBindingArity" (PWild) (ELit (LInt 0)))
(DTypeSig true "patIsVar" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patIsVar" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patIsVar" (PWild) (EVar "False"))
(DTypeSig true "isOmittedElse" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOmittedElse" ((PCon "ELit" (PCon "LUnit"))) (EVar "True"))
(DFunDef false "isOmittedElse" (PWild) (EVar "False"))
(DTypeSig true "valueSpanLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "valueSpanLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "valueSpanLoc" ((PCon "ELet" PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "valueSpanLoc") (EVar "body")))
(DFunDef false "valueSpanLoc" ((PCon "ELetGroup" PWild (PVar "body"))) (EApp (EVar "valueSpanLoc") (EVar "body")))
(DFunDef false "valueSpanLoc" ((PCon "EBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoExpr" (PVar "e"))) () (EApp (EVar "valueSpanLoc") (EVar "e"))) (arm PWild () (EApp (EVar "exprSpanLoc") (EApp (EVar "EBlock") (EVar "stmts"))))))
(DFunDef false "valueSpanLoc" ((PVar "e")) (EApp (EVar "exprSpanLoc") (EVar "e")))
# MARK
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupLocalFlag" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "localSourceName" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "appSpineName" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "DoStmt" true) (mem "Expr" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "listLen" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DTypeSig true "stmtSpanLoc" (TyFun (TyCon "DoStmt") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "stmtSpanLoc" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DFunDef false "stmtSpanLoc" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "exprSpanLoc") (EVar "e")))
(DTypeSig true "baseName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "baseName" ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild))) (EApp (EVar "writtenName") (EVar "x")))
(DFunDef false "baseName" ((POr (PCon "EDictAt" (PVar "x") PWild PWild) (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EVar "writtenName") (EApp (EVar "localSourceName") (EVar "x"))))
(DFunDef false "baseName" (PWild) (EVar "None"))
(DTypeSig false "writtenName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "writtenName" ((PVar "x")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "$"))) (EVar "x")) (arm (PList (PVar "written")) ((GBool (EBinOp "/=" (EVar "written") (ELit (LString ""))))) (EApp (EVar "Some") (EVar "written"))) (arm PWild () (EVar "None"))))
(DTypeSig true "occurrenceName" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "occurrenceName" ((POr (PCon "EVar" (PVar "x")) (PCon "ERef" (PVar "x") PWild) (PCon "EMethodAt" (PVar "x") PWild PWild) (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "occurrenceName" (PWild) (EVar "None"))
(DTypeSig true "buildsValue" (TyFun (TyCon "Expr") (TyCon "Bool")))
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
(DTypeSig true "calleeName" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "calleeName" ((PVar "env") (PVar "appExpr")) (EMatch (EApp (EVar "appSpineName") (EVar "appExpr")) (arm (PCon "Some" (PVar "name")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "lookupLocalFlag") (EVar "env")) (EVar "name"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))
(DTypeSig true "takesAPartsValue" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "takesAPartsValue" ((POr (PCon "EIf" PWild PWild PWild) (PCon "EMatch" PWild PWild))) (EVar "True"))
(DFunDef false "takesAPartsValue" ((POr (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "EBlock" PWild))) (EVar "True"))
(DFunDef false "takesAPartsValue" (PWild) (EVar "False"))
(DTypeSig true "endsIn" (TyFun (TyFun (TyCon "Expr") (TyCon "Bool")) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELoc" PWild (PVar "e"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EIf" PWild (PVar "t") (PVar "e"))) (EBinOp "||" (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "t")) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e"))))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EMatch" PWild (PVar "arms"))) (EApp (EApp (EVar "anyList") (ELam ((PCon "Arm" PWild PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))) (EVar "arms")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELet" PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "ELetGroup" PWild (PVar "body"))) (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "body")))
(DFunDef false "endsIn" ((PVar "leaf") (PCon "EBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoExpr" (PVar "e"))) () (EApp (EApp (EVar "endsIn") (EVar "leaf")) (EVar "e"))) (arm PWild () (EVar "False"))))
(DFunDef false "endsIn" ((PVar "leaf") (PVar "e")) (EApp (EVar "leaf") (EVar "e")))
(DTypeSig true "appSpineExpr" (TyFun (TyCon "Expr") (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "appSpineExpr" ((PVar "e")) (EApp (EApp (EVar "appSpineExprGo") (EVar "e")) (EListLit)))
(DTypeSig false "appSpineExprGo" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpineExprGo" ((PCon "EApp" (PVar "f") (PVar "x")) (PVar "args")) (EApp (EApp (EVar "appSpineExprGo") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args"))))
(DFunDef false "appSpineExprGo" ((PCon "ELoc" PWild (PCon "EApp" (PVar "f") (PVar "x"))) (PVar "args")) (EApp (EApp (EVar "appSpineExprGo") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "args")))
(DFunDef false "appSpineExprGo" ((PVar "e") (PVar "args")) (ETuple (EVar "e") (EVar "args")))
(DTypeSig true "plainAppHead" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "plainAppHead" ((PCon "ELoc" PWild (PVar "inner"))) (EApp (EVar "plainAppHead") (EVar "inner")))
(DFunDef false "plainAppHead" ((PCon "EVar" PWild)) (EVar "True"))
(DFunDef false "plainAppHead" ((PCon "ERef" PWild PWild)) (EVar "True"))
(DFunDef false "plainAppHead" ((PCon "EDictAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "plainAppHead" (PWild) (EVar "False"))
(DTypeSig true "lamUnderLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))
(DFunDef false "lamUnderLoc" ((PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EVar "Some") (ETuple (EVar "None") (EVar "pats") (EVar "body"))))
(DFunDef false "lamUnderLoc" ((PCon "ELoc" (PVar "l") (PCon "ELam" (PVar "pats") (PVar "body")))) (EApp (EVar "Some") (ETuple (EApp (EVar "Some") (EVar "l")) (EVar "pats") (EVar "body"))))
(DFunDef false "lamUnderLoc" ((PCon "ELoc" PWild (PAs "inner" (PCon "ELoc" PWild PWild)))) (EApp (EVar "lamUnderLoc") (EVar "inner")))
(DFunDef false "lamUnderLoc" (PWild) (EVar "None"))
(DTypeSig true "appArgExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "appArgExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appArgExpr") (EVar "e")))
(DFunDef false "appArgExpr" ((PCon "EApp" PWild (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "appArgExpr" (PWild) (EVar "None"))
(DTypeSig true "appCalleeExpr" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "appCalleeExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appCalleeExpr") (EVar "e")))
(DFunDef false "appCalleeExpr" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "appCalleeExpr" (PWild) (EVar "None"))
(DTypeSig true "sourceBindingArity" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "sourceBindingArity" ((PCon "ELoc" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EDoOrigin" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EAnnot" (PVar "expr") PWild)) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "EHeadAnnot" (PVar "expr") PWild)) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "ELetGroup" PWild (PVar "expr"))) (EApp (EVar "sourceBindingArity") (EVar "expr")))
(DFunDef false "sourceBindingArity" ((PCon "ELam" (PVar "pats") PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "sourceBindingArity" (PWild) (ELit (LInt 0)))
(DTypeSig true "patIsVar" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patIsVar" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "patIsVar" (PWild) (EVar "False"))
(DTypeSig true "isOmittedElse" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isOmittedElse" ((PCon "ELit" (PCon "LUnit"))) (EVar "True"))
(DFunDef false "isOmittedElse" (PWild) (EVar "False"))
(DTypeSig true "valueSpanLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "valueSpanLoc" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "valueSpanLoc" ((PCon "ELet" PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "valueSpanLoc") (EVar "body")))
(DFunDef false "valueSpanLoc" ((PCon "ELetGroup" PWild (PVar "body"))) (EApp (EVar "valueSpanLoc") (EVar "body")))
(DFunDef false "valueSpanLoc" ((PCon "EBlock" (PVar "stmts"))) (EMatch (EApp (EVar "last") (EVar "stmts")) (arm (PCon "Some" (PCon "DoExpr" (PVar "e"))) () (EApp (EVar "valueSpanLoc") (EVar "e"))) (arm PWild () (EApp (EVar "exprSpanLoc") (EApp (EVar "EBlock") (EVar "stmts"))))))
(DFunDef false "valueSpanLoc" ((PVar "e")) (EApp (EVar "exprSpanLoc") (EVar "e")))
