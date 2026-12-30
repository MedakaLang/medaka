# META
source_lines=98
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/let_checks.mdk - which refutable `let`s keep the decision that tests
-- them, and the pass that folds every other one back into a plain `let`.

import ir.match_decision.{treeFailSiteOpt}
import ir.constructor_facts.{ConstructorFacts(..)}
import frontend.ast.{Lit(..), Loc(..), Pat(..)}
import ir.core_walk.{
  mapBindBodies, mapChildren, mapImplBody, mapProgram, mapStmt
}
import ir.core_ir.{
  CExpr(..), CArm(..), CStmt(..), CBind(..), CImplEntry(..), CProgram(..),
  CTree(..), FailSite(..)
}
import support.ordmap.{omLookup}
import support.util.{anyList, isEmptyL}

-- ── which refutable lets keep their decision (see `letDecision`) ─────────────
-- The emitting lowering (`lowerProgramEmitWith`, both backends) tests a refutable `let`
-- through its decision; every other consumer gets the plain `CLet`/`CSLet` back,
-- unchanged.  The decision is kept only where the pattern can really miss, by the
-- program's constructor table, so a `let` on a single-constructor type keeps its
-- unchecked destructure.

-- A `let` pattern the decision is kept for; `noLetCheck` keeps none.
export
noLetCheck : Pat -> Bool
noLetCheck _ = False

-- [p] can miss a value of its type: a constructor with a sibling (or one the table
-- does not know), a list, or a literal other than `()`, anywhere in it.  A record
-- pattern still unresolved after `rewriteProgramRecPats` keeps the plain `let`.
export
patCanMiss : ConstructorFacts -> Pat -> Bool
patCanMiss _ PWild = False
patCanMiss _ (PVar _ _ _) = False
patCanMiss _ (PLit LUnit) = False
patCanMiss _ (PLit _) = True
patCanMiss sib (PAs _ _ _ p | PLoc _ p) = patCanMiss sib p
patCanMiss sib (PTuple ps) = anyList (patCanMiss sib) ps
patCanMiss sib (PCon c _ ps) =
  ctorHasSibling sib c || anyList (patCanMiss sib) ps
patCanMiss _ (PRec _ _ _ _) = False
patCanMiss _ (PCons _ _ | PList _ | POr _ | PRng _ _ _ | PAnn _ _) = True

-- Whether the type of constructor [c] declares another constructor, by the
-- rows of the program's (ctor, type) table: the first row for a constructor
-- name gives its type, as the emitter's `ctorTypeOf` reads it, and every row
-- of that type counts.  A constructor the table does not hold is taken to have
-- a sibling.
ctorHasSibling : ConstructorFacts -> String -> Bool
ctorHasSibling facts c = match omLookup c facts.owners
  Some ty => match omLookup ty facts.rosters
    Some (_ :: _ :: _) => True
    Some _ => False
    None => True
  None => True

-- the let-refute site of a one-arm decision `letDecision` built, else None.
letDecisionSite : CTree -> Option Loc
letDecisionSite t = match treeFailSiteOpt t
  Some (LetRefuted l) => Some l
  _ => None

export
refoldProgram : (Pat -> Bool) -> CProgram -> CProgram
refoldProgram keep = mapProgram (refoldBind keep) (refoldImpl keep)

export
refoldBind : (Pat -> Bool) -> CBind -> CBind
refoldBind keep = mapBindBodies (refoldExpr keep)

export
refoldImpl : (Pat -> Bool) -> CImplEntry -> CImplEntry
refoldImpl keep = mapImplBody (_ body => refoldExpr keep body)

refoldExpr : (Pat -> Bool) -> CExpr -> CExpr
refoldExpr keep (CDecision scrut [CArm pat [] body] tree)
  | isSome (letDecisionSite tree) && not (keep pat) =
    CLet False pat (refoldExpr keep scrut) (refoldExpr keep body)
refoldExpr keep (CBlock stmts) = CBlock (refoldStmts keep stmts)
refoldExpr keep e = mapChildren (refoldExpr keep) e

-- A block that ends with a `lowerStmts` let decision gets its `let` statement
-- back, followed by the statements the decision took as its body.  A kept decision
-- that ended the block takes Unit as its body in place of the empty block.
refoldStmts : (Pat -> Bool) -> List CStmt -> List CStmt
refoldStmts _ [] = []
refoldStmts keep [CSExpr (CDecision scrut [CArm pat [] (CBlock rest)] tree)]
  | isSome (letDecisionSite tree) =
    let scrut2 = refoldExpr keep scrut
    if keep pat then
      let body =
        if isEmptyL rest then CLit LUnit else CBlock (refoldStmts keep rest)
      [CSExpr (CDecision scrut2 [CArm pat [] body] tree)]
    else
      CSLet False pat scrut2 :: refoldStmts keep rest
refoldStmts keep (s :: rest) =
  mapStmt (refoldExpr keep) s :: refoldStmts keep rest
# DESUGAR
(DUse false (UseGroup ("ir" "match_decision") ((mem "treeFailSiteOpt" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapBindBodies" false) (mem "mapChildren" false) (mem "mapImplBody" false) (mem "mapProgram" false) (mem "mapStmt" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CArm" true) (mem "CStmt" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CTree" true) (mem "FailSite" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "isEmptyL" false))))
(DTypeSig true "noLetCheck" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "noLetCheck" (PWild) (EVar "False"))
(DTypeSig true "patCanMiss" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "patCanMiss" (PWild (PCon "PWild")) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PVar" PWild PWild PWild)) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PLit" (PCon "LUnit"))) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PLit" PWild)) (EVar "True"))
(DFunDef false "patCanMiss" ((PVar "sib") (POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patCanMiss") (EVar "sib")) (EVar "p")))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patCanMiss") (EVar "sib"))) (EVar "ps")))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBinOp "||" (EApp (EApp (EVar "ctorHasSibling") (EVar "sib")) (EVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "patCanMiss") (EVar "sib"))) (EVar "ps"))))
(DFunDef false "patCanMiss" (PWild (PCon "PRec" PWild PWild PWild PWild)) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (POr (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild))) (EVar "True"))
(DTypeSig false "ctorHasSibling" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorHasSibling" ((PVar "facts") (PVar "c")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "owners")) (arm (PCon "Some" (PVar "ty")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EVar "facts") "rosters")) (arm (PCon "Some" (PCons PWild (PCons PWild PWild))) () (EVar "True")) (arm (PCon "Some" PWild) () (EVar "False")) (arm (PCon "None") () (EVar "True")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "letDecisionSite" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "letDecisionSite" ((PVar "t")) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PCon "LetRefuted" (PVar "l"))) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None"))))
(DTypeSig true "refoldProgram" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "refoldProgram" ((PVar "keep")) (EApp (EApp (EVar "mapProgram") (EApp (EVar "refoldBind") (EVar "keep"))) (EApp (EVar "refoldImpl") (EVar "keep"))))
(DTypeSig true "refoldBind" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "refoldBind" ((PVar "keep")) (EApp (EVar "mapBindBodies") (EApp (EVar "refoldExpr") (EVar "keep"))))
(DTypeSig true "refoldImpl" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "refoldImpl" ((PVar "keep")) (EApp (EVar "mapImplBody") (ELam (PWild (PVar "body")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body")))))
(DTypeSig false "refoldExpr" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CDecision" (PVar "scrut") (PList (PCon "CArm" (PVar "pat") (PList) (PVar "body"))) (PVar "tree"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "letDecisionSite") (EVar "tree"))) (EApp (EVar "not") (EApp (EVar "keep") (EVar "pat")))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "stmts"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PVar "e")) (EApp (EApp (EVar "mapChildren") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "e")))
(DTypeSig false "refoldStmts" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "refoldStmts" (PWild (PList)) (EListLit))
(DFunDef false "refoldStmts" ((PVar "keep") (PList (PCon "CSExpr" (PCon "CDecision" (PVar "scrut") (PList (PCon "CArm" (PVar "pat") (PList) (PCon "CBlock" (PVar "rest")))) (PVar "tree"))))) (EIf (EApp (EVar "isSome") (EApp (EVar "letDecisionSite") (EVar "tree"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (DoExpr (EIf (EApp (EVar "keep") (EVar "pat")) (EBlock (DoLet false false (PVar "body") (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EApp (EVar "CLit") (EVar "LUnit")) (EApp (EVar "CBlock") (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest"))))) (DoExpr (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut2")) (EListLit (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EListLit)) (EVar "body")))) (EVar "tree")))))) (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "scrut2")) (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refoldStmts" ((PVar "keep") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "mapStmt") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "s")) (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest"))))
# MARK
(DUse false (UseGroup ("ir" "match_decision") ((mem "treeFailSiteOpt" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapBindBodies" false) (mem "mapChildren" false) (mem "mapImplBody" false) (mem "mapProgram" false) (mem "mapStmt" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CArm" true) (mem "CStmt" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CTree" true) (mem "FailSite" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "isEmptyL" false))))
(DTypeSig true "noLetCheck" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "noLetCheck" (PWild) (EVar "False"))
(DTypeSig true "patCanMiss" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "patCanMiss" (PWild (PCon "PWild")) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PVar" PWild PWild PWild)) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PLit" (PCon "LUnit"))) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (PCon "PLit" PWild)) (EVar "True"))
(DFunDef false "patCanMiss" ((PVar "sib") (POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patCanMiss") (EVar "sib")) (EVar "p")))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EVar "anyList") (EApp (EVar "patCanMiss") (EVar "sib"))) (EVar "ps")))
(DFunDef false "patCanMiss" ((PVar "sib") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBinOp "||" (EApp (EApp (EVar "ctorHasSibling") (EVar "sib")) (EVar "c")) (EApp (EApp (EVar "anyList") (EApp (EVar "patCanMiss") (EVar "sib"))) (EVar "ps"))))
(DFunDef false "patCanMiss" (PWild (PCon "PRec" PWild PWild PWild PWild)) (EVar "False"))
(DFunDef false "patCanMiss" (PWild (POr (PCon "PCons" PWild PWild) (PCon "PList" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild))) (EVar "True"))
(DTypeSig false "ctorHasSibling" (TyFun (TyCon "ConstructorFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "ctorHasSibling" ((PVar "facts") (PVar "c")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "owners")) (arm (PCon "Some" (PVar "ty")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "ty")) (EFieldAccess (EVar "facts") "rosters")) (arm (PCon "Some" (PCons PWild (PCons PWild PWild))) () (EVar "True")) (arm (PCon "Some" PWild) () (EVar "False")) (arm (PCon "None") () (EVar "True")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "letDecisionSite" (TyFun (TyCon "CTree") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "letDecisionSite" ((PVar "t")) (EMatch (EApp (EVar "treeFailSiteOpt") (EVar "t")) (arm (PCon "Some" (PCon "LetRefuted" (PVar "l"))) () (EApp (EVar "Some") (EVar "l"))) (arm PWild () (EVar "None"))))
(DTypeSig true "refoldProgram" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "refoldProgram" ((PVar "keep")) (EApp (EApp (EVar "mapProgram") (EApp (EVar "refoldBind") (EVar "keep"))) (EApp (EVar "refoldImpl") (EVar "keep"))))
(DTypeSig true "refoldBind" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "refoldBind" ((PVar "keep")) (EApp (EVar "mapBindBodies") (EApp (EVar "refoldExpr") (EVar "keep"))))
(DTypeSig true "refoldImpl" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "refoldImpl" ((PVar "keep")) (EApp (EVar "mapImplBody") (ELam (PWild (PVar "body")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body")))))
(DTypeSig false "refoldExpr" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CDecision" (PVar "scrut") (PList (PCon "CArm" (PVar "pat") (PList) (PVar "body"))) (PVar "tree"))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "letDecisionSite") (EVar "tree"))) (EApp (EVar "not") (EApp (EVar "keep") (EVar "pat")))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "pat")) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "body"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refoldExpr" ((PVar "keep") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "stmts"))))
(DFunDef false "refoldExpr" ((PVar "keep") (PVar "e")) (EApp (EApp (EVar "mapChildren") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "e")))
(DTypeSig false "refoldStmts" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "refoldStmts" (PWild (PList)) (EListLit))
(DFunDef false "refoldStmts" ((PVar "keep") (PList (PCon "CSExpr" (PCon "CDecision" (PVar "scrut") (PList (PCon "CArm" (PVar "pat") (PList) (PCon "CBlock" (PVar "rest")))) (PVar "tree"))))) (EIf (EApp (EVar "isSome") (EApp (EVar "letDecisionSite") (EVar "tree"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "refoldExpr") (EVar "keep")) (EVar "scrut"))) (DoExpr (EIf (EApp (EVar "keep") (EVar "pat")) (EBlock (DoLet false false (PVar "body") (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EApp (EVar "CLit") (EVar "LUnit")) (EApp (EVar "CBlock") (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest"))))) (DoExpr (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut2")) (EListLit (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EListLit)) (EVar "body")))) (EVar "tree")))))) (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "False")) (EVar "pat")) (EVar "scrut2")) (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refoldStmts" ((PVar "keep") (PCons (PVar "s") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "mapStmt") (EApp (EVar "refoldExpr") (EVar "keep"))) (EVar "s")) (EApp (EApp (EVar "refoldStmts") (EVar "keep")) (EVar "rest"))))
