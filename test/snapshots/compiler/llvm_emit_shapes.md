# META
source_lines=129
stages=DESUGAR,MARK
# SOURCE
-- Questions about Core shapes that need no emission state.

import backend.llvm_emit_types.{dedupS}
import backend.trmc_analysis.{lengthS, freeVarsClauses, bindName}
import frontend.ast.{Pat(..)}
import ir.core_ir.{CExpr(..), CBind(..), CClause(..)}
import support.ordmap.{omInsert, omEmpty}

-- the operands of a LEFT-nested `++` spine, left to right, given the already
-- collected `rest` (the right-hand operands of the enclosing nodes).  Descends only
-- through the left operand; any other node is one operand.  Inner nodes' tag/site
-- are not used by `++`, so they are ignored.
export
flattenConcat : CExpr -> List CExpr -> List CExpr
flattenConcat (CBinPrim "++" x y _ _) rest = flattenConcat x (y :: rest)
flattenConcat other rest = other :: rest

-- the `let` shapes `bindLet` lowers: every non-recursive pattern, and a recursive
-- `let` only when it binds a function.
export
letBinds : Bool -> Pat -> CExpr -> Bool
letBinds False _ _ = True
letBinds True (PVar _ _ _) (CLam _ _) = True
letBinds True _ _ = False

-- the maximal leading run of LOCAL FUNCTION bindings (non-empty params) — a nullary
-- VALUE binding (`CBind _ [CClause [] _]`) ends the run.
export
takeFnRun : List CBind -> List CBind
takeFnRun [] = []
takeFnRun ((CBind _ [CClause [] _] _ _) :: _) = []
takeFnRun (b :: rest) = b :: takeFnRun rest

-- The names a local function reads that are neither its own nor its clauses'
-- parameters, each once.
export
clausesReads : String -> List CClause -> List String
clausesReads self clauses =
  dedupS (freeVarsClauses (omInsert self () omEmpty) clauses)

export
hasArgs : List CExpr -> Bool
hasArgs [] = False
hasArgs _ = True

export
nthStr : List String -> Int -> String
nthStr (x :: _) 0 = x
nthStr (_ :: rest) i = nthStr rest (i - 1)
nthStr [] _ = panic "llvm: discriminating arg index out of range"

export
maxInt : Int -> Int -> Int
-- The prelude's `max` takes an `Ord` dictionary.
-- lint-disable-next-line rule-if-max-min
maxInt a b = if a >= b then a else b

export
listContains : List Int -> Int -> Bool
listContains [] _ = False
listContains (x :: rest) v
  | x == v = True
  | otherwise = listContains rest v

export
clauseArity : List (List Pat, CExpr) -> Int
clauseArity ((pats, _) :: _) = lengthS pats
clauseArity [] = 0

-- the first clause's patterns (for counting leading dict params); [] when no clause.
export
firstClausePats : List (List Pat, CExpr) -> List Pat
firstClausePats ((pats, _) :: _) = pats
firstClausePats [] = []

-- a readable tag for the unsupported-pattern panic.
export
ptag : Pat -> String
ptag (PTuple _) = "PTuple"
ptag (PCons _ _) = "PCons"
ptag (PList _) = "PList"
ptag (PAs _ _ _ _) = "PAs"
ptag (PRng _ _ _) = "PRng"
ptag (PRec _ _ _ _) = "PRec"
ptag _ = "?"

-- every clause's params are all plain PVars (the single-clause TRMC ABI shape).
export
allClausesPVar : List (List Pat, CExpr) -> Bool
allClausesPVar [] = True
allClausesPVar ((pats, _) :: rest) = allPVar pats && allClausesPVar rest

-- the (List Pat, CExpr) clause pairs of a fn-bind, in source order.
export
clausePairs : List CClause -> List (List Pat, CExpr)
clausePairs [] = []
clausePairs ((CClause pats body) :: rest) = (pats, body) :: clausePairs rest

-- Is every parameter a plain variable?
export
allPVar : List Pat -> Bool
allPVar [] = True
allPVar ((PVar _ _ _) :: rest) = allPVar rest
allPVar _ = False

-- a function binding = non-`main`, first clause has at least one parameter.
export
isFnBind : CBind -> Bool
isFnBind (CBind "main" _ _ _) = False
isFnBind (CBind _ ((CClause (_ :: _) _) :: _) _ _) = True
isFnBind _ = False

export
collectFns : List CBind -> List String
collectFns [] = []
collectFns (b :: rest) =
  if isFnBind b then bindName b :: collectFns rest else collectFns rest

export
fnBinds : List CBind -> List CBind
fnBinds [] = []
fnBinds (b :: rest) = if isFnBind b then b :: fnBinds rest else fnBinds rest

-- the nullary value bindings (non-`main`, no parameters), in source order.
export
valBinds : List CBind -> List CBind
valBinds [] = []
valBinds ((CBind "main" _cs _ _) :: rest) = valBinds rest
valBinds (b :: rest) = if isFnBind b then valBinds rest else b :: valBinds rest
# DESUGAR
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "dedupS" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false) (mem "freeVarsClauses" false) (mem "bindName" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CBind" true) (mem "CClause" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omEmpty" false))))
(DTypeSig true "flattenConcat" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "flattenConcat" ((PCon "CBinPrim" (PLit (LString "++")) (PVar "x") (PVar "y") PWild PWild) (PVar "rest")) (EApp (EApp (EVar "flattenConcat") (EVar "x")) (EBinOp "::" (EVar "y") (EVar "rest"))))
(DFunDef false "flattenConcat" ((PVar "other") (PVar "rest")) (EBinOp "::" (EVar "other") (EVar "rest")))
(DTypeSig true "letBinds" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "letBinds" ((PCon "False") PWild PWild) (EVar "True"))
(DFunDef false "letBinds" ((PCon "True") (PCon "PVar" PWild PWild PWild) (PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "letBinds" ((PCon "True") PWild PWild) (EVar "False"))
(DTypeSig true "takeFnRun" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "takeFnRun" ((PList)) (EListLit))
(DFunDef false "takeFnRun" ((PCons (PCon "CBind" PWild (PList (PCon "CClause" (PList) PWild)) PWild PWild) PWild)) (EListLit))
(DFunDef false "takeFnRun" ((PCons (PVar "b") (PVar "rest"))) (EBinOp "::" (EVar "b") (EApp (EVar "takeFnRun") (EVar "rest"))))
(DTypeSig true "clausesReads" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clausesReads" ((PVar "self") (PVar "clauses")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVarsClauses") (EApp (EApp (EApp (EVar "omInsert") (EVar "self")) (ELit LUnit)) (EVar "omEmpty"))) (EVar "clauses"))))
(DTypeSig true "hasArgs" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))
(DFunDef false "hasArgs" ((PList)) (EVar "False"))
(DFunDef false "hasArgs" (PWild) (EVar "True"))
(DTypeSig true "nthStr" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "nthStr" ((PCons (PVar "x") PWild) (PLit (LInt 0))) (EVar "x"))
(DFunDef false "nthStr" ((PCons PWild (PVar "rest")) (PVar "i")) (EApp (EApp (EVar "nthStr") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))))
(DFunDef false "nthStr" ((PList) PWild) (EApp (EVar "panic") (ELit (LString "llvm: discriminating arg index out of range"))))
(DTypeSig true "maxInt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxInt" ((PVar "a") (PVar "b")) (EIf (EBinOp ">=" (EVar "a") (EVar "b")) (EVar "a") (EVar "b")))
(DTypeSig true "listContains" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "listContains" ((PList) PWild) (EVar "False"))
(DFunDef false "listContains" ((PCons (PVar "x") (PVar "rest")) (PVar "v")) (EIf (EBinOp "==" (EVar "x") (EVar "v")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "listContains") (EVar "rest")) (EVar "v")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "clauseArity" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Int")))
(DFunDef false "clauseArity" ((PCons (PTuple (PVar "pats") PWild) PWild)) (EApp (EVar "lengthS") (EVar "pats")))
(DFunDef false "clauseArity" ((PList)) (ELit (LInt 0)))
(DTypeSig true "firstClausePats" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "firstClausePats" ((PCons (PTuple (PVar "pats") PWild) PWild)) (EVar "pats"))
(DFunDef false "firstClausePats" ((PList)) (EListLit))
(DTypeSig true "ptag" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "ptag" ((PCon "PTuple" PWild)) (ELit (LString "PTuple")))
(DFunDef false "ptag" ((PCon "PCons" PWild PWild)) (ELit (LString "PCons")))
(DFunDef false "ptag" ((PCon "PList" PWild)) (ELit (LString "PList")))
(DFunDef false "ptag" ((PCon "PAs" PWild PWild PWild PWild)) (ELit (LString "PAs")))
(DFunDef false "ptag" ((PCon "PRng" PWild PWild PWild)) (ELit (LString "PRng")))
(DFunDef false "ptag" ((PCon "PRec" PWild PWild PWild PWild)) (ELit (LString "PRec")))
(DFunDef false "ptag" (PWild) (ELit (LString "?")))
(DTypeSig true "allClausesPVar" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))
(DFunDef false "allClausesPVar" ((PList)) (EVar "True"))
(DFunDef false "allClausesPVar" ((PCons (PTuple (PVar "pats") PWild) (PVar "rest"))) (EBinOp "&&" (EApp (EVar "allPVar") (EVar "pats")) (EApp (EVar "allClausesPVar") (EVar "rest"))))
(DTypeSig true "clausePairs" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "clausePairs" ((PList)) (EListLit))
(DFunDef false "clausePairs" ((PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "pats") (EVar "body")) (EApp (EVar "clausePairs") (EVar "rest"))))
(DTypeSig true "allPVar" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "allPVar" ((PList)) (EVar "True"))
(DFunDef false "allPVar" ((PCons (PCon "PVar" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "allPVar") (EVar "rest")))
(DFunDef false "allPVar" (PWild) (EVar "False"))
(DTypeSig true "isFnBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isFnBind" ((PCon "CBind" (PLit (LString "main")) PWild PWild PWild)) (EVar "False"))
(DFunDef false "isFnBind" ((PCon "CBind" PWild (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isFnBind" (PWild) (EVar "False"))
(DTypeSig true "collectFns" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectFns" ((PList)) (EListLit))
(DFunDef false "collectFns" ((PCons (PVar "b") (PVar "rest"))) (EIf (EApp (EVar "isFnBind") (EVar "b")) (EBinOp "::" (EApp (EVar "bindName") (EVar "b")) (EApp (EVar "collectFns") (EVar "rest"))) (EApp (EVar "collectFns") (EVar "rest"))))
(DTypeSig true "fnBinds" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "fnBinds" ((PList)) (EListLit))
(DFunDef false "fnBinds" ((PCons (PVar "b") (PVar "rest"))) (EIf (EApp (EVar "isFnBind") (EVar "b")) (EBinOp "::" (EVar "b") (EApp (EVar "fnBinds") (EVar "rest"))) (EApp (EVar "fnBinds") (EVar "rest"))))
(DTypeSig true "valBinds" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "valBinds" ((PList)) (EListLit))
(DFunDef false "valBinds" ((PCons (PCon "CBind" (PLit (LString "main")) (PVar "_cs") PWild PWild) (PVar "rest"))) (EApp (EVar "valBinds") (EVar "rest")))
(DFunDef false "valBinds" ((PCons (PVar "b") (PVar "rest"))) (EIf (EApp (EVar "isFnBind") (EVar "b")) (EApp (EVar "valBinds") (EVar "rest")) (EBinOp "::" (EVar "b") (EApp (EVar "valBinds") (EVar "rest")))))
# MARK
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "dedupS" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false) (mem "freeVarsClauses" false) (mem "bindName" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CBind" true) (mem "CClause" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omEmpty" false))))
(DTypeSig true "flattenConcat" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "flattenConcat" ((PCon "CBinPrim" (PLit (LString "++")) (PVar "x") (PVar "y") PWild PWild) (PVar "rest")) (EApp (EApp (EVar "flattenConcat") (EVar "x")) (EBinOp "::" (EVar "y") (EVar "rest"))))
(DFunDef false "flattenConcat" ((PVar "other") (PVar "rest")) (EBinOp "::" (EVar "other") (EVar "rest")))
(DTypeSig true "letBinds" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "letBinds" ((PCon "False") PWild PWild) (EVar "True"))
(DFunDef false "letBinds" ((PCon "True") (PCon "PVar" PWild PWild PWild) (PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "letBinds" ((PCon "True") PWild PWild) (EVar "False"))
(DTypeSig true "takeFnRun" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "takeFnRun" ((PList)) (EListLit))
(DFunDef false "takeFnRun" ((PCons (PCon "CBind" PWild (PList (PCon "CClause" (PList) PWild)) PWild PWild) PWild)) (EListLit))
(DFunDef false "takeFnRun" ((PCons (PVar "b") (PVar "rest"))) (EBinOp "::" (EVar "b") (EApp (EVar "takeFnRun") (EVar "rest"))))
(DTypeSig true "clausesReads" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clausesReads" ((PVar "self") (PVar "clauses")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVarsClauses") (EApp (EApp (EApp (EVar "omInsert") (EVar "self")) (ELit LUnit)) (EVar "omEmpty"))) (EVar "clauses"))))
(DTypeSig true "hasArgs" (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Bool")))
(DFunDef false "hasArgs" ((PList)) (EVar "False"))
(DFunDef false "hasArgs" (PWild) (EVar "True"))
(DTypeSig true "nthStr" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "nthStr" ((PCons (PVar "x") PWild) (PLit (LInt 0))) (EVar "x"))
(DFunDef false "nthStr" ((PCons PWild (PVar "rest")) (PVar "i")) (EApp (EApp (EVar "nthStr") (EVar "rest")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))))
(DFunDef false "nthStr" ((PList) PWild) (EApp (EVar "panic") (ELit (LString "llvm: discriminating arg index out of range"))))
(DTypeSig true "maxInt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "maxInt" ((PVar "a") (PVar "b")) (EIf (EBinOp ">=" (EVar "a") (EVar "b")) (EVar "a") (EVar "b")))
(DTypeSig true "listContains" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "listContains" ((PList) PWild) (EVar "False"))
(DFunDef false "listContains" ((PCons (PVar "x") (PVar "rest")) (PVar "v")) (EIf (EBinOp "==" (EVar "x") (EVar "v")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "listContains") (EVar "rest")) (EVar "v")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "clauseArity" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Int")))
(DFunDef false "clauseArity" ((PCons (PTuple (PVar "pats") PWild) PWild)) (EApp (EVar "lengthS") (EVar "pats")))
(DFunDef false "clauseArity" ((PList)) (ELit (LInt 0)))
(DTypeSig true "firstClausePats" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "firstClausePats" ((PCons (PTuple (PVar "pats") PWild) PWild)) (EVar "pats"))
(DFunDef false "firstClausePats" ((PList)) (EListLit))
(DTypeSig true "ptag" (TyFun (TyCon "Pat") (TyCon "String")))
(DFunDef false "ptag" ((PCon "PTuple" PWild)) (ELit (LString "PTuple")))
(DFunDef false "ptag" ((PCon "PCons" PWild PWild)) (ELit (LString "PCons")))
(DFunDef false "ptag" ((PCon "PList" PWild)) (ELit (LString "PList")))
(DFunDef false "ptag" ((PCon "PAs" PWild PWild PWild PWild)) (ELit (LString "PAs")))
(DFunDef false "ptag" ((PCon "PRng" PWild PWild PWild)) (ELit (LString "PRng")))
(DFunDef false "ptag" ((PCon "PRec" PWild PWild PWild PWild)) (ELit (LString "PRec")))
(DFunDef false "ptag" (PWild) (ELit (LString "?")))
(DTypeSig true "allClausesPVar" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyCon "Bool")))
(DFunDef false "allClausesPVar" ((PList)) (EVar "True"))
(DFunDef false "allClausesPVar" ((PCons (PTuple (PVar "pats") PWild) (PVar "rest"))) (EBinOp "&&" (EApp (EVar "allPVar") (EVar "pats")) (EApp (EVar "allClausesPVar") (EVar "rest"))))
(DTypeSig true "clausePairs" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))))
(DFunDef false "clausePairs" ((PList)) (EListLit))
(DFunDef false "clausePairs" ((PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "pats") (EVar "body")) (EApp (EVar "clausePairs") (EVar "rest"))))
(DTypeSig true "allPVar" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "allPVar" ((PList)) (EVar "True"))
(DFunDef false "allPVar" ((PCons (PCon "PVar" PWild PWild PWild) (PVar "rest"))) (EApp (EVar "allPVar") (EVar "rest")))
(DFunDef false "allPVar" (PWild) (EVar "False"))
(DTypeSig true "isFnBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isFnBind" ((PCon "CBind" (PLit (LString "main")) PWild PWild PWild)) (EVar "False"))
(DFunDef false "isFnBind" ((PCon "CBind" PWild (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild) PWild PWild)) (EVar "True"))
(DFunDef false "isFnBind" (PWild) (EVar "False"))
(DTypeSig true "collectFns" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectFns" ((PList)) (EListLit))
(DFunDef false "collectFns" ((PCons (PVar "b") (PVar "rest"))) (EIf (EApp (EVar "isFnBind") (EVar "b")) (EBinOp "::" (EApp (EVar "bindName") (EVar "b")) (EApp (EVar "collectFns") (EVar "rest"))) (EApp (EVar "collectFns") (EVar "rest"))))
(DTypeSig true "fnBinds" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "fnBinds" ((PList)) (EListLit))
(DFunDef false "fnBinds" ((PCons (PVar "b") (PVar "rest"))) (EIf (EApp (EVar "isFnBind") (EVar "b")) (EBinOp "::" (EVar "b") (EApp (EVar "fnBinds") (EVar "rest"))) (EApp (EVar "fnBinds") (EVar "rest"))))
(DTypeSig true "valBinds" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "valBinds" ((PList)) (EListLit))
(DFunDef false "valBinds" ((PCons (PCon "CBind" (PLit (LString "main")) (PVar "_cs") PWild PWild) (PVar "rest"))) (EApp (EVar "valBinds") (EVar "rest")))
(DFunDef false "valBinds" ((PCons (PVar "b") (PVar "rest"))) (EIf (EApp (EVar "isFnBind") (EVar "b")) (EApp (EVar "valBinds") (EVar "rest")) (EBinOp "::" (EVar "b") (EApp (EVar "valBinds") (EVar "rest")))))
