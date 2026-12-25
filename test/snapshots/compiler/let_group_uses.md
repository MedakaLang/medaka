# META
source_lines=126
stages=DESUGAR,MARK
# SOURCE
-- How a `let`/`where` group uses its own function bindings, read once for the whole
-- group before its first binding is emitted.

import ir.core_ir.{
  CArm(..),
  CBind(..),
  CClause(..),
  CExpr(..),
  CField(..),
  CGuard(..),
  CStmt(..),
  MethodEvidence(..),
  givenNames,
}
import ir.core_walk.{patBinders}
import backend.trmc_analysis.{bindNames, clauseArityOf, flattenApp}
import support.ordmap.{OrdMap, omDelete, omEmpty, omInsert, omLookup, omSize}
import support.util.{listLen}

-- Each function binding of [binds] that is used as a closure value, with the
-- position of the last binding that uses it so; the group's body stands at the
-- position after the last binding.  Any occurrence but the head of an application to
-- exactly the function's arity is such a use: passed as an argument, returned,
-- stored, matched on, partially applied or over-applied.
--
-- A binder that rebinds a name hides the function in what it covers.  A guard is
-- read as if its arm's pattern bound nothing, which can only find more uses.
export
closureUses : List CBind -> CExpr -> OrdMap Int
closureUses binds body =
  let fns = fold trackFn omEmpty binds
  let (end, found) =
    fold
      ((i, acc) (CBind _ clauses _ _) =>
        (i + 1, fold (inClause i fns) acc clauses))
      (0, omEmpty)
      binds
  inExpr end fns found body

-- the group's functions, each with its arity
trackFn : OrdMap Int -> CBind -> OrdMap Int
trackFn fns (CBind _ [CClause [] _] _ _) = fns
trackFn fns (CBind name clauses _ _) = omInsert name (clauseArityOf clauses) fns

-- [found] with the uses of [fns] in an expression at position [i] of the group
inExpr : Int -> OrdMap Int -> OrdMap Int -> CExpr -> OrdMap Int
inExpr i fns found ex = if omSize fns == 0 then found else go found ex
  where
    all acc es = fold go acc es
    go acc (CLit _) = acc
    go acc (CVar x _) = note i fns acc x
    go acc (app@(CApp _ _ _)) = match flattenApp app []
      (CVar f _, args) =>
        let applied = match omLookup f fns
          Some arity if arity == listLen args => acc
          _ => note i fns acc f
        all applied args
      (hd, args) => all (go acc hd) args
    go acc (CLam ps b) = inExpr i (hide (flatMap patBinders ps) fns) acc b
    go acc (CLet recF pat e1 e2) =
      let inner = hide (patBinders pat) fns
      inExpr i inner (inExpr i (if recF then inner else fns) acc e1) e2
    go acc (CLetGroup binds b) =
      let inner = hide (bindNames binds) fns
      let inBinds =
        fold
          (acc2 (CBind _ clauses _ _) => fold (inClause i inner) acc2 clauses)
          acc
          binds
      inExpr i inner inBinds b
    go acc (CMatch scrut arms) = fold (inArm i fns) (go acc scrut) arms
    go acc (CDecision scrut arms _) = fold (inArm i fns) (go acc scrut) arms
    go acc (CIf c t f) = all acc [c, t, f]
    go acc (CBinPrim _ l r _ _) = go (go acc l) r
    go acc (CUnOp _ x _ _) = go acc x
    go acc (CTuple es) = all acc es
    go acc (CList es) = all acc es
    go acc (CArray es) = all acc es
    go acc (CRangeList lo hi _) = go (go acc lo) hi
    go acc (CRangeArray lo hi _) = go (go acc lo) hi
    go acc (CRecord _ fields) = inFields acc fields
    go acc (CFieldAccess e _ _ _) = go acc e
    go acc (CRecordUpdate _ base updates) = inFields (go acc base) updates
    go acc (CVariantUpdate _ base updates) = inFields (go acc base) updates
    go acc (CBlock stmts) = inStmts i fns acc stmts
    -- a dictionary an occurrence passes is no function of the group, but a name
    -- that is one counts as used
    go acc (CMethod _ (MethodEvidence _ _ route implRoutes methRoutes)) =
      fold
        (note i fns)
        acc
        (flatMap givenNames (route :: implRoutes ++ methRoutes))
    go acc (CDict _ routes) = fold (note i fns) acc (flatMap givenNames routes)
    go acc (CStatic e) = go acc e
    inFields acc fields = fold (acc2 (CField _ _ e) => go acc2 e) acc fields

note : Int -> OrdMap Int -> OrdMap Int -> String -> OrdMap Int
note i fns found x = match omLookup x fns
  Some _ => omInsert x i found
  None => found

hide : List String -> OrdMap Int -> OrdMap Int
hide names fns = fold (m n => omDelete n m) fns names

inClause : Int -> OrdMap Int -> OrdMap Int -> CClause -> OrdMap Int
inClause i fns found (CClause pats body) =
  inExpr i (hide (flatMap patBinders pats) fns) found body

inArm : Int -> OrdMap Int -> OrdMap Int -> CArm -> OrdMap Int
inArm i fns found (CArm pat guards body) =
  inExpr i (hide (patBinders pat) fns) (fold (inGuard i fns) found guards) body
-- a candidate's body is its owner arm's, read there
inArm i fns found (CArmAlt _ guards _) = fold (inGuard i fns) found guards

inGuard : Int -> OrdMap Int -> OrdMap Int -> CGuard -> OrdMap Int
inGuard i fns found (CGBool e | CGBind _ e) = inExpr i fns found e

inStmts : Int -> OrdMap Int -> OrdMap Int -> List CStmt -> OrdMap Int
inStmts _ _ found [] = found
inStmts i fns found ((CSExpr e) :: rest) =
  inStmts i fns (inExpr i fns found e) rest
inStmts i fns found ((CSLet _ pat e) :: rest) =
  inStmts i (hide (patBinders pat) fns) (inExpr i fns found e) rest
-- an assignment to the name replaces the value its call sites reach
inStmts i fns found ((CSAssign x e) :: rest) =
  inStmts i fns (inExpr i fns (note i fns found x) e) rest
# DESUGAR
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "MethodEvidence" true) (mem "givenNames" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindNames" false) (mem "clauseArityOf" false) (mem "flattenApp" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DTypeSig true "closureUses" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "closureUses" ((PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "fns") (EApp (EApp (EApp (EVar "fold") (EVar "trackFn")) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PTuple (PVar "end") (PVar "found")) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "i") (PVar "acc")) (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "inClause") (EVar "i")) (EVar "fns"))) (EVar "acc")) (EVar "clauses"))))) (ETuple (ELit (LInt 0)) (EVar "omEmpty"))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "end")) (EVar "fns")) (EVar "found")) (EVar "body")))))
(DTypeSig false "trackFn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "trackFn" ((PVar "fns") (PCon "CBind" PWild (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EVar "fns"))
(DFunDef false "trackFn" ((PVar "fns") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "clauseArityOf") (EVar "clauses"))) (EVar "fns")))
(DTypeSig false "inExpr" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inExpr" ((PVar "i") (PVar "fns") (PVar "found") (PVar "ex")) (ELetGroup ((lgb "all" (clause ((PVar "acc") (PVar "es")) (EApp (EApp (EApp (EVar "fold") (EVar "go")) (EVar "acc")) (EVar "es")))) (lgb "go" (clause ((PVar "acc") (PCon "CLit" PWild)) (EVar "acc")) (clause ((PVar "acc") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns")) (EVar "acc")) (EVar "x"))) (clause ((PVar "acc") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EBlock (DoLet false false (PVar "applied") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "fns")) (arm (PCon "Some" (PVar "arity")) ((GBool (EBinOp "==" (EVar "arity") (EApp (EVar "listLen") (EVar "args"))))) (EVar "acc")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns")) (EVar "acc")) (EVar "f"))))) (DoExpr (EApp (EApp (EVar "all") (EVar "applied")) (EVar "args"))))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EVar "all") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "hd"))) (EVar "args"))))) (clause ((PVar "acc") (PCon "CLam" (PVar "ps") (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EApp (EApp (EVar "hide") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "fns"))) (EVar "acc")) (EVar "b"))) (clause ((PVar "acc") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "hide") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "fns"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "inner")) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EIf (EVar "recF") (EVar "inner") (EVar "fns"))) (EVar "acc")) (EVar "e1"))) (EVar "e2"))))) (clause ((PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "hide") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "fns"))) (DoLet false false (PVar "inBinds") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "inClause") (EVar "i")) (EVar "inner"))) (EVar "acc2")) (EVar "clauses")))) (EVar "acc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "inner")) (EVar "inBinds")) (EVar "b"))))) (clause ((PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "inArm") (EVar "i")) (EVar "fns"))) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (clause ((PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "inArm") (EVar "i")) (EVar "fns"))) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (clause ((PVar "acc") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EVar "all") (EVar "acc")) (EListLit (EVar "c") (EVar "t") (EVar "f")))) (clause ((PVar "acc") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EApp (EVar "go") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "l"))) (EVar "r"))) (clause ((PVar "acc") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "x"))) (clause ((PVar "acc") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EVar "all") (EVar "acc")) (EVar "es"))) (clause ((PVar "acc") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "all") (EVar "acc")) (EVar "es"))) (clause ((PVar "acc") (PCon "CArray" (PVar "es"))) (EApp (EApp (EVar "all") (EVar "acc")) (EVar "es"))) (clause ((PVar "acc") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "go") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "lo"))) (EVar "hi"))) (clause ((PVar "acc") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "go") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "lo"))) (EVar "hi"))) (clause ((PVar "acc") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "inFields") (EVar "acc")) (EVar "fields"))) (clause ((PVar "acc") (PCon "CFieldAccess" (PVar "e") PWild PWild PWild)) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "e"))) (clause ((PVar "acc") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "updates"))) (EApp (EApp (EVar "inFields") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "base"))) (EVar "updates"))) (clause ((PVar "acc") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "updates"))) (EApp (EApp (EVar "inFields") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "base"))) (EVar "updates"))) (clause ((PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "inStmts") (EVar "i")) (EVar "fns")) (EVar "acc")) (EVar "stmts"))) (clause ((PVar "acc") (PCon "CMethod" PWild (PCon "MethodEvidence" PWild PWild (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns"))) (EVar "acc")) (EApp (EApp (EVar "flatMap") (EVar "givenNames")) (EBinOp "::" (EVar "route") (EBinOp "++" (EVar "implRoutes") (EVar "methRoutes")))))) (clause ((PVar "acc") (PCon "CDict" PWild (PVar "routes"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns"))) (EVar "acc")) (EApp (EApp (EVar "flatMap") (EVar "givenNames")) (EVar "routes")))) (clause ((PVar "acc") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "e")))) (lgb "inFields" (clause ((PVar "acc") (PVar "fields")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EVar "go") (EVar "acc2")) (EVar "e")))) (EVar "acc")) (EVar "fields"))))) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "fns")) (ELit (LInt 0))) (EVar "found") (EApp (EApp (EVar "go") (EVar "found")) (EVar "ex")))))
(DTypeSig false "note" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "note" ((PVar "i") (PVar "fns") (PVar "found") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "fns")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "i")) (EVar "found"))) (arm (PCon "None") () (EVar "found"))))
(DTypeSig false "hide" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "hide" ((PVar "names") (PVar "fns")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "n")) (EApp (EApp (EVar "omDelete") (EVar "n")) (EVar "m")))) (EVar "fns")) (EVar "names")))
(DTypeSig false "inClause" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CClause") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inClause" ((PVar "i") (PVar "fns") (PVar "found") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EApp (EApp (EVar "hide") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "fns"))) (EVar "found")) (EVar "body")))
(DTypeSig false "inArm" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CArm") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inArm" ((PVar "i") (PVar "fns") (PVar "found") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EApp (EApp (EVar "hide") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "fns"))) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "inGuard") (EVar "i")) (EVar "fns"))) (EVar "found")) (EVar "guards"))) (EVar "body")))
(DFunDef false "inArm" ((PVar "i") (PVar "fns") (PVar "found") (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "inGuard") (EVar "i")) (EVar "fns"))) (EVar "found")) (EVar "guards")))
(DTypeSig false "inGuard" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CGuard") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inGuard" ((PVar "i") (PVar "fns") (PVar "found") (POr (PCon "CGBool" (PVar "e")) (PCon "CGBind" PWild (PVar "e")))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "fns")) (EVar "found")) (EVar "e")))
(DTypeSig false "inStmts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inStmts" (PWild PWild (PVar "found") (PList)) (EVar "found"))
(DFunDef false "inStmts" ((PVar "i") (PVar "fns") (PVar "found") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "inStmts") (EVar "i")) (EVar "fns")) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "fns")) (EVar "found")) (EVar "e"))) (EVar "rest")))
(DFunDef false "inStmts" ((PVar "i") (PVar "fns") (PVar "found") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "inStmts") (EVar "i")) (EApp (EApp (EVar "hide") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "fns"))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "fns")) (EVar "found")) (EVar "e"))) (EVar "rest")))
(DFunDef false "inStmts" ((PVar "i") (PVar "fns") (PVar "found") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "inStmts") (EVar "i")) (EVar "fns")) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "fns")) (EApp (EApp (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns")) (EVar "found")) (EVar "x"))) (EVar "e"))) (EVar "rest")))
# MARK
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "MethodEvidence" true) (mem "givenNames" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindNames" false) (mem "clauseArityOf" false) (mem "flattenApp" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DTypeSig true "closureUses" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "closureUses" ((PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "fns") (EApp (EApp (EApp (EMethodRef "fold") (EVar "trackFn")) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PTuple (PVar "end") (PVar "found")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "i") (PVar "acc")) (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "inClause") (EVar "i")) (EVar "fns"))) (EVar "acc")) (EVar "clauses"))))) (ETuple (ELit (LInt 0)) (EVar "omEmpty"))) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "end")) (EVar "fns")) (EVar "found")) (EVar "body")))))
(DTypeSig false "trackFn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "trackFn" ((PVar "fns") (PCon "CBind" PWild (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EVar "fns"))
(DFunDef false "trackFn" ((PVar "fns") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "clauseArityOf") (EVar "clauses"))) (EVar "fns")))
(DTypeSig false "inExpr" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inExpr" ((PVar "i") (PVar "fns") (PVar "found") (PVar "ex")) (ELetGroup ((lgb "all" (clause ((PVar "acc") (PVar "es")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "go")) (EVar "acc")) (EVar "es")))) (lgb "go" (clause ((PVar "acc") (PCon "CLit" PWild)) (EVar "acc")) (clause ((PVar "acc") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns")) (EVar "acc")) (EVar "x"))) (clause ((PVar "acc") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "app")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EBlock (DoLet false false (PVar "applied") (EMatch (EApp (EApp (EVar "omLookup") (EVar "f")) (EVar "fns")) (arm (PCon "Some" (PVar "arity")) ((GBool (EBinOp "==" (EVar "arity") (EApp (EVar "listLen") (EVar "args"))))) (EVar "acc")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns")) (EVar "acc")) (EVar "f"))))) (DoExpr (EApp (EApp (EDictApp "all") (EVar "applied")) (EVar "args"))))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EDictApp "all") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "hd"))) (EVar "args"))))) (clause ((PVar "acc") (PCon "CLam" (PVar "ps") (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EApp (EApp (EVar "hide") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "ps"))) (EVar "fns"))) (EVar "acc")) (EVar "b"))) (clause ((PVar "acc") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "hide") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "fns"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "inner")) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EIf (EVar "recF") (EVar "inner") (EVar "fns"))) (EVar "acc")) (EVar "e1"))) (EVar "e2"))))) (clause ((PVar "acc") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "hide") (EApp (EVar "bindNames") (EVar "binds"))) (EVar "fns"))) (DoLet false false (PVar "inBinds") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "inClause") (EVar "i")) (EVar "inner"))) (EVar "acc2")) (EVar "clauses")))) (EVar "acc")) (EVar "binds"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "inner")) (EVar "inBinds")) (EVar "b"))))) (clause ((PVar "acc") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "inArm") (EVar "i")) (EVar "fns"))) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (clause ((PVar "acc") (PCon "CDecision" (PVar "scrut") (PVar "arms") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "inArm") (EVar "i")) (EVar "fns"))) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "scrut"))) (EVar "arms"))) (clause ((PVar "acc") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EDictApp "all") (EVar "acc")) (EListLit (EVar "c") (EVar "t") (EVar "f")))) (clause ((PVar "acc") (PCon "CBinPrim" PWild (PVar "l") (PVar "r") PWild PWild)) (EApp (EApp (EVar "go") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "l"))) (EVar "r"))) (clause ((PVar "acc") (PCon "CUnOp" PWild (PVar "x") PWild PWild)) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "x"))) (clause ((PVar "acc") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EDictApp "all") (EVar "acc")) (EVar "es"))) (clause ((PVar "acc") (PCon "CList" (PVar "es"))) (EApp (EApp (EDictApp "all") (EVar "acc")) (EVar "es"))) (clause ((PVar "acc") (PCon "CArray" (PVar "es"))) (EApp (EApp (EDictApp "all") (EVar "acc")) (EVar "es"))) (clause ((PVar "acc") (PCon "CRangeList" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "go") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "lo"))) (EVar "hi"))) (clause ((PVar "acc") (PCon "CRangeArray" (PVar "lo") (PVar "hi") PWild)) (EApp (EApp (EVar "go") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "lo"))) (EVar "hi"))) (clause ((PVar "acc") (PCon "CRecord" PWild (PVar "fields"))) (EApp (EApp (EVar "inFields") (EVar "acc")) (EVar "fields"))) (clause ((PVar "acc") (PCon "CFieldAccess" (PVar "e") PWild PWild PWild)) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "e"))) (clause ((PVar "acc") (PCon "CRecordUpdate" PWild (PVar "base") (PVar "updates"))) (EApp (EApp (EVar "inFields") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "base"))) (EVar "updates"))) (clause ((PVar "acc") (PCon "CVariantUpdate" PWild (PVar "base") (PVar "updates"))) (EApp (EApp (EVar "inFields") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "base"))) (EVar "updates"))) (clause ((PVar "acc") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "inStmts") (EVar "i")) (EVar "fns")) (EVar "acc")) (EVar "stmts"))) (clause ((PVar "acc") (PCon "CMethod" PWild (PCon "MethodEvidence" PWild PWild (PVar "route") (PVar "implRoutes") (PVar "methRoutes")))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns"))) (EVar "acc")) (EApp (EApp (EDictApp "flatMap") (EVar "givenNames")) (EBinOp "::" (EVar "route") (EBinOp "++" (EVar "implRoutes") (EVar "methRoutes")))))) (clause ((PVar "acc") (PCon "CDict" PWild (PVar "routes"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns"))) (EVar "acc")) (EApp (EApp (EDictApp "flatMap") (EVar "givenNames")) (EVar "routes")))) (clause ((PVar "acc") (PCon "CStatic" (PVar "e"))) (EApp (EApp (EVar "go") (EVar "acc")) (EVar "e")))) (lgb "inFields" (clause ((PVar "acc") (PVar "fields")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PCon "CField" PWild PWild (PVar "e"))) (EApp (EApp (EVar "go") (EVar "acc2")) (EVar "e")))) (EVar "acc")) (EVar "fields"))))) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "fns")) (ELit (LInt 0))) (EVar "found") (EApp (EApp (EVar "go") (EVar "found")) (EVar "ex")))))
(DTypeSig false "note" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "note" ((PVar "i") (PVar "fns") (PVar "found") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "fns")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "i")) (EVar "found"))) (arm (PCon "None") () (EVar "found"))))
(DTypeSig false "hide" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "hide" ((PVar "names") (PVar "fns")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "n")) (EApp (EApp (EVar "omDelete") (EVar "n")) (EVar "m")))) (EVar "fns")) (EVar "names")))
(DTypeSig false "inClause" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CClause") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inClause" ((PVar "i") (PVar "fns") (PVar "found") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EApp (EApp (EVar "hide") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "fns"))) (EVar "found")) (EVar "body")))
(DTypeSig false "inArm" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CArm") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inArm" ((PVar "i") (PVar "fns") (PVar "found") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EApp (EApp (EVar "hide") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "fns"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "inGuard") (EVar "i")) (EVar "fns"))) (EVar "found")) (EVar "guards"))) (EVar "body")))
(DFunDef false "inArm" ((PVar "i") (PVar "fns") (PVar "found") (PCon "CArmAlt" PWild (PVar "guards") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "inGuard") (EVar "i")) (EVar "fns"))) (EVar "found")) (EVar "guards")))
(DTypeSig false "inGuard" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CGuard") (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inGuard" ((PVar "i") (PVar "fns") (PVar "found") (POr (PCon "CGBool" (PVar "e")) (PCon "CGBind" PWild (PVar "e")))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "fns")) (EVar "found")) (EVar "e")))
(DTypeSig false "inStmts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))))
(DFunDef false "inStmts" (PWild PWild (PVar "found") (PList)) (EVar "found"))
(DFunDef false "inStmts" ((PVar "i") (PVar "fns") (PVar "found") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "inStmts") (EVar "i")) (EVar "fns")) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "fns")) (EVar "found")) (EVar "e"))) (EVar "rest")))
(DFunDef false "inStmts" ((PVar "i") (PVar "fns") (PVar "found") (PCons (PCon "CSLet" PWild (PVar "pat") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "inStmts") (EVar "i")) (EApp (EApp (EVar "hide") (EApp (EVar "patBinders") (EVar "pat"))) (EVar "fns"))) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "fns")) (EVar "found")) (EVar "e"))) (EVar "rest")))
(DFunDef false "inStmts" ((PVar "i") (PVar "fns") (PVar "found") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "inStmts") (EVar "i")) (EVar "fns")) (EApp (EApp (EApp (EApp (EVar "inExpr") (EVar "i")) (EVar "fns")) (EApp (EApp (EApp (EApp (EVar "note") (EVar "i")) (EVar "fns")) (EVar "found")) (EVar "x"))) (EVar "e"))) (EVar "rest")))
