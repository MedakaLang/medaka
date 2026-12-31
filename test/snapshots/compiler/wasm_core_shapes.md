# META
source_lines=55
stages=DESUGAR,MARK
# SOURCE
-- Questions about Core shapes that the Wasm planner and the Wasm emitter both ask.

import frontend.ast.{Pat(..)}
import ir.core_ir.{CBind(..), CClause(..), CExpr(..), CStmt(..)}
import backend.trmc_analysis.{armBody}
import support.util.{anyList, fallthroughName}

-- Top-level nullary values become globals; `main` remains the program entry.
export
isValBind : CBind -> Bool
isValBind (CBind name [CClause [] _] _ _) = name /= "main"
isValBind _ = False

-- a fn binding needs clause-dispatch coalescing (W4) if it has >1 clause or any
-- non-PVar/PWild parameter (an inner-match on the args).
export
multiOrPatternClauses : List CClause -> Bool
multiOrPatternClauses [] = False
multiOrPatternClauses [CClause pats _] =
  anyList (p => not (isPlainParam p)) pats
multiOrPatternClauses _ = True

export
isPlainParam : Pat -> Bool
isPlainParam (PVar _ _ _) = True
isPlainParam PWild = True
isPlainParam _ = False

export
appHead : CExpr -> CExpr
appHead (CApp f _ _) = appHead f
appHead (CStatic e) = appHead e
appHead e = e

export
exprHasFallthrough : CExpr -> Bool
exprHasFallthrough (CVar x _) = x == fallthroughName
exprHasFallthrough (CApp f args _) =
  exprHasFallthrough f || anyList exprHasFallthrough args
exprHasFallthrough (CIf c t f) =
  exprHasFallthrough c || exprHasFallthrough t || exprHasFallthrough f
exprHasFallthrough (CLet _ _ e1 e2) =
  exprHasFallthrough e1 || exprHasFallthrough e2
exprHasFallthrough (CLetGroup _ body) = exprHasFallthrough body
exprHasFallthrough (CStatic e) = exprHasFallthrough e
exprHasFallthrough (CBlock stmts) = anyList stmtHasFallthrough stmts
exprHasFallthrough (CDecision scrut arms _) =
  exprHasFallthrough scrut || anyList (a => exprHasFallthrough (armBody a)) arms
exprHasFallthrough (CLit _ | CLam _ _ | CMatch _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _) =
  False

stmtHasFallthrough : CStmt -> Bool
stmtHasFallthrough (CSExpr e) = exprHasFallthrough e
stmtHasFallthrough (CSLet _ _ e) = exprHasFallthrough e
stmtHasFallthrough (CSAssign _ e) = exprHasFallthrough e
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CStmt" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "armBody" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "fallthroughName" false))))
(DTypeSig true "isValBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isValBind" ((PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))
(DFunDef false "isValBind" (PWild) (EVar "False"))
(DTypeSig true "multiOrPatternClauses" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "multiOrPatternClauses" ((PList)) (EVar "False"))
(DFunDef false "multiOrPatternClauses" ((PList (PCon "CClause" (PVar "pats") PWild))) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))) (EVar "pats")))
(DFunDef false "multiOrPatternClauses" (PWild) (EVar "True"))
(DTypeSig true "isPlainParam" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isPlainParam" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isPlainParam" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isPlainParam" (PWild) (EVar "False"))
(DTypeSig true "appHead" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "appHead" ((PCon "CApp" (PVar "f") PWild PWild)) (EApp (EVar "appHead") (EVar "f")))
(DFunDef false "appHead" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "appHead") (EVar "e")))
(DFunDef false "appHead" ((PVar "e")) (EVar "e"))
(DTypeSig true "exprHasFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "exprHasFallthrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "exprHasFallthrough" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "f")) (EApp (EApp (EVar "anyList") (EVar "exprHasFallthrough")) (EVar "args"))))
(DFunDef false "exprHasFallthrough" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "c")) (EApp (EVar "exprHasFallthrough") (EVar "t"))) (EApp (EVar "exprHasFallthrough") (EVar "f"))))
(DFunDef false "exprHasFallthrough" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "e1")) (EApp (EVar "exprHasFallthrough") (EVar "e2"))))
(DFunDef false "exprHasFallthrough" ((PCon "CLetGroup" PWild (PVar "body"))) (EApp (EVar "exprHasFallthrough") (EVar "body")))
(DFunDef false "exprHasFallthrough" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "exprHasFallthrough" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EVar "stmtHasFallthrough")) (EVar "stmts")))
(DFunDef false "exprHasFallthrough" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "scrut")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "armBody") (EVar "a"))))) (EVar "arms"))))
(DFunDef false "exprHasFallthrough" ((POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "stmtHasFallthrough" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSAssign" PWild (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CStmt" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "armBody" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "fallthroughName" false))))
(DTypeSig true "isValBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isValBind" ((PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))
(DFunDef false "isValBind" (PWild) (EVar "False"))
(DTypeSig true "multiOrPatternClauses" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Bool")))
(DFunDef false "multiOrPatternClauses" ((PList)) (EVar "False"))
(DFunDef false "multiOrPatternClauses" ((PList (PCon "CClause" (PVar "pats") PWild))) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isPlainParam") (EVar "p"))))) (EVar "pats")))
(DFunDef false "multiOrPatternClauses" (PWild) (EVar "True"))
(DTypeSig true "isPlainParam" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "isPlainParam" ((PCon "PVar" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isPlainParam" ((PCon "PWild")) (EVar "True"))
(DFunDef false "isPlainParam" (PWild) (EVar "False"))
(DTypeSig true "appHead" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "appHead" ((PCon "CApp" (PVar "f") PWild PWild)) (EApp (EVar "appHead") (EVar "f")))
(DFunDef false "appHead" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "appHead") (EVar "e")))
(DFunDef false "appHead" ((PVar "e")) (EVar "e"))
(DTypeSig true "exprHasFallthrough" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "exprHasFallthrough" ((PCon "CVar" (PVar "x") PWild)) (EBinOp "==" (EVar "x") (EVar "fallthroughName")))
(DFunDef false "exprHasFallthrough" ((PCon "CApp" (PVar "f") (PVar "args") PWild)) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "f")) (EApp (EApp (EVar "anyList") (EVar "exprHasFallthrough")) (EVar "args"))))
(DFunDef false "exprHasFallthrough" ((PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "||" (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "c")) (EApp (EVar "exprHasFallthrough") (EVar "t"))) (EApp (EVar "exprHasFallthrough") (EVar "f"))))
(DFunDef false "exprHasFallthrough" ((PCon "CLet" PWild PWild (PVar "e1") (PVar "e2"))) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "e1")) (EApp (EVar "exprHasFallthrough") (EVar "e2"))))
(DFunDef false "exprHasFallthrough" ((PCon "CLetGroup" PWild (PVar "body"))) (EApp (EVar "exprHasFallthrough") (EVar "body")))
(DFunDef false "exprHasFallthrough" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "exprHasFallthrough" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "anyList") (EVar "stmtHasFallthrough")) (EVar "stmts")))
(DFunDef false "exprHasFallthrough" ((PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EBinOp "||" (EApp (EVar "exprHasFallthrough") (EVar "scrut")) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "exprHasFallthrough") (EApp (EVar "armBody") (EVar "a"))))) (EVar "arms"))))
(DFunDef false "exprHasFallthrough" ((POr (PCon "CLit" PWild) (PCon "CLam" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild))) (EVar "False"))
(DTypeSig false "stmtHasFallthrough" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSExpr" (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSLet" PWild PWild (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
(DFunDef false "stmtHasFallthrough" ((PCon "CSAssign" PWild (PVar "e"))) (EApp (EVar "exprHasFallthrough") (EVar "e")))
