# META
source_lines=38
stages=DESUGAR,MARK
# SOURCE
-- A function's clauses as closures: one for each candidate of an or-pattern, all of
-- them reporting the function's first clause as their site.

import eval.value.{Value(..), EvalEnv}
import frontend.ast.{Loc, Pat, FunClause(..), Expr, paramCandidates}
import types.expr_loc.{noTrapLoc}

-- one clause of a function, with the site its closure reports
public export data SitedClause = SitedClause (List Pat) Expr Loc

export
funClauseToClause : Loc -> FunClause -> SitedClause
funClauseToClause site (FunClause pats body) = SitedClause pats body site

-- A function's clauses, each whose parameters hold or-patterns repeated once per
-- candidate, so a guard chain that falls through under one alternative re-tries
-- the next before the next clause.
export
orClauses : List SitedClause -> List SitedClause
orClauses clauses = flatMap orClause clauses

orClause : SitedClause -> List SitedClause
orClause (SitedClause pats body site) =
  map (ps => SitedClause ps body site) (paramCandidates pats)

export
groupSite : List SitedClause -> Loc
groupSite ((SitedClause _ _ site) :: _) = site
groupSite [] = noTrapLoc

export
clauseClosure : EvalEnv (Value e) -> Loc -> SitedClause -> Value e
clauseClosure env site (SitedClause pats body _) = VClosure env pats body site

export
isNullary : List Pat -> Bool
isNullary [] = True
isNullary _ = False
# DESUGAR
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "Pat" false) (mem "FunClause" true) (mem "Expr" false) (mem "paramCandidates" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "noTrapLoc" false))))
(DData Public "SitedClause" () ((variant "SitedClause" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))) ())
(DTypeSig true "funClauseToClause" (TyFun (TyCon "Loc") (TyFun (TyCon "FunClause") (TyCon "SitedClause"))))
(DFunDef false "funClauseToClause" ((PVar "site") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "SitedClause") (EVar "pats")) (EVar "body")) (EVar "site")))
(DTypeSig true "orClauses" (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyApp (TyCon "List") (TyCon "SitedClause"))))
(DFunDef false "orClauses" ((PVar "clauses")) (EApp (EApp (EVar "flatMap") (EVar "orClause")) (EVar "clauses")))
(DTypeSig false "orClause" (TyFun (TyCon "SitedClause") (TyApp (TyCon "List") (TyCon "SitedClause"))))
(DFunDef false "orClause" ((PCon "SitedClause" (PVar "pats") (PVar "body") (PVar "site"))) (EApp (EApp (EVar "map") (ELam ((PVar "ps")) (EApp (EApp (EApp (EVar "SitedClause") (EVar "ps")) (EVar "body")) (EVar "site")))) (EApp (EVar "paramCandidates") (EVar "pats"))))
(DTypeSig true "groupSite" (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyCon "Loc")))
(DFunDef false "groupSite" ((PCons (PCon "SitedClause" PWild PWild (PVar "site")) PWild)) (EVar "site"))
(DFunDef false "groupSite" ((PList)) (EVar "noTrapLoc"))
(DTypeSig true "clauseClosure" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Loc") (TyFun (TyCon "SitedClause") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "clauseClosure" ((PVar "env") (PVar "site") (PCon "SitedClause" (PVar "pats") (PVar "body") PWild)) (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "site")))
(DTypeSig true "isNullary" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isNullary" ((PList)) (EVar "True"))
(DFunDef false "isNullary" (PWild) (EVar "False"))
# MARK
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "Pat" false) (mem "FunClause" true) (mem "Expr" false) (mem "paramCandidates" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "noTrapLoc" false))))
(DData Public "SitedClause" () ((variant "SitedClause" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyCon "Loc")))) ())
(DTypeSig true "funClauseToClause" (TyFun (TyCon "Loc") (TyFun (TyCon "FunClause") (TyCon "SitedClause"))))
(DFunDef false "funClauseToClause" ((PVar "site") (PCon "FunClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "SitedClause") (EVar "pats")) (EVar "body")) (EVar "site")))
(DTypeSig true "orClauses" (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyApp (TyCon "List") (TyCon "SitedClause"))))
(DFunDef false "orClauses" ((PVar "clauses")) (EApp (EApp (EDictApp "flatMap") (EVar "orClause")) (EVar "clauses")))
(DTypeSig false "orClause" (TyFun (TyCon "SitedClause") (TyApp (TyCon "List") (TyCon "SitedClause"))))
(DFunDef false "orClause" ((PCon "SitedClause" (PVar "pats") (PVar "body") (PVar "site"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ps")) (EApp (EApp (EApp (EVar "SitedClause") (EVar "ps")) (EVar "body")) (EVar "site")))) (EApp (EVar "paramCandidates") (EVar "pats"))))
(DTypeSig true "groupSite" (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyCon "Loc")))
(DFunDef false "groupSite" ((PCons (PCon "SitedClause" PWild PWild (PVar "site")) PWild)) (EVar "site"))
(DFunDef false "groupSite" ((PList)) (EVar "noTrapLoc"))
(DTypeSig true "clauseClosure" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Loc") (TyFun (TyCon "SitedClause") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "clauseClosure" ((PVar "env") (PVar "site") (PCon "SitedClause" (PVar "pats") (PVar "body") PWild)) (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "site")))
(DTypeSig true "isNullary" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Bool")))
(DFunDef false "isNullary" ((PList)) (EVar "True"))
(DFunDef false "isNullary" (PWild) (EVar "False"))
