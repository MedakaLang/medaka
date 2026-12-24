# META
source_lines=92
stages=DESUGAR,MARK
# SOURCE
-- A module's declarations as an importer sees them: every body it does not read
-- replaced.
--
-- A `check` hands a stdlib module it serves from its interface file to desugar,
-- resolve and the drive as its heads (`driver/interface_files.servedHeads`).  An
-- importer reads a declaration's name, patterns, signature, type and location, so a
-- head keeps those and holds one replacement body that `isHeadBody` recognises, which
-- lets the drive refuse to check a module it was handed as heads
-- (`types/serve_policy.mdk`).  One body an importer does read: whether a definition
-- with no parameters that takes a dictionary is a value decides what a name bound to it
-- generalizes over (`types/tc_groups.clausesDenoteValue`), so an impl method and a
-- constrained function written without parameters keep theirs.

import frontend.ast.{
  Decl(..), Expr(..), FunClause(..), ImplMethod(..), LetBind(..), Lit(..),
  Loc(..), Ty(..)
}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey}

-- [decls] with every function clause, impl method, `test`, `prop` and top-level
-- `let rec` clause keeping its name, patterns, signature and location and losing
-- its body.  A top-level function [kept] names stays whole, and so does an
-- interface's default method: an impl that omits the method takes the default.
export
declHeads : (String -> Bool) -> List Decl -> List Decl
declHeads kept decls =
  map
    (declHead kept (omFromNames (flatMap constrainedName decls) omEmpty))
    decls

-- The name a signature with a written context declares.
constrainedName : Decl -> List String
constrainedName (DAttrib _ inner) = constrainedName inner
constrainedName (DTypeSig _ name (TyConstrained _ _) _) = [name]
constrainedName _ = []

declHead : (String -> Bool) -> OrdMap Unit -> Decl -> Decl
declHead kept constrained decl = go decl
  where
    go (DAttrib attrs inner) = DAttrib attrs (go inner)
    go (d@(DFunDef pub name pats _ site binder))
      | kept name || isEmpty pats && omHasKey name constrained = d
      | otherwise = DFunDef pub name pats headBody site binder
    go (d@(DImpl { methods, ... })) =
      DImpl { d | methods = map implMethodHead methods }
    go (DTest pub name loc _) = DTest pub name loc headBody
    go (DProp pub name params loc _) = DProp pub name params loc headBody
    go (DLetGroup pub binds) = DLetGroup pub (map letBindHead binds)
    go (d@(DTypeSig _ _ _ _ | DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DInterface {} | DTypeAlias {} | DNewtype {})) =
      d

implMethodHead : ImplMethod -> ImplMethod
implMethodHead (m@(ImplMethod _ [] _)) = m
implMethodHead (ImplMethod name pats _) = ImplMethod name pats headBody

letBindHead : LetBind -> LetBind
letBindHead (LetBind name clauses site binder) =
  LetBind name (map clauseHead clauses) site binder

clauseHead : FunClause -> FunClause
clauseHead (FunClause pats _) = FunClause pats headBody

-- Whether [e] is the body a head holds in place of its own.
export
isHeadBody : Expr -> Bool
isHeadBody (ELoc site inner) = site == headSite || isHeadBody inner
isHeadBody _ = False

-- Whether [decl] holds a body that `declHead` replaced, over the same forms.
export
hasHeadBody : Decl -> Bool
hasHeadBody (DAttrib _ inner) = hasHeadBody inner
hasHeadBody (DFunDef _ _ _ body _ _) = isHeadBody body
hasHeadBody (DImpl { methods, ... }) =
  any ((ImplMethod _ _ body) => isHeadBody body) methods
hasHeadBody (DTest _ _ _ body) = isHeadBody body
hasHeadBody (DProp _ _ _ _ body) = isHeadBody body
hasHeadBody (DLetGroup _ binds) =
  any
    ((LetBind _ clauses _ _) =>
      any ((FunClause _ body) => isHeadBody body) clauses)
    binds
hasHeadBody (DTypeSig _ _ _ _ | DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DInterface {} | DTypeAlias {} | DNewtype {}) =
  False

-- The replacement body: a unit under a span no parser gives (line 0), so it
-- names no binder and no source body can equal it.
headBody : Expr
headBody = ELoc headSite (ELit LUnit)

headSite : Loc
headSite = Loc "<declaration head>" 0 0 0 0
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "ImplMethod" true) (mem "LetBind" true) (mem "Lit" true) (mem "Loc" true) (mem "Ty" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DTypeSig true "declHeads" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "declHeads" ((PVar "kept") (PVar "decls")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "declHead") (EVar "kept")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "constrainedName")) (EVar "decls"))) (EVar "omEmpty")))) (EVar "decls")))
(DTypeSig false "constrainedName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrainedName" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "constrainedName") (EVar "inner")))
(DFunDef false "constrainedName" ((PCon "DTypeSig" PWild (PVar "name") (PCon "TyConstrained" PWild PWild) PWild)) (EListLit (EVar "name")))
(DFunDef false "constrainedName" (PWild) (EListLit))
(DTypeSig false "declHead" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "declHead" ((PVar "kept") (PVar "constrained") (PVar "decl")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "go") (EVar "inner")))) (clause ((PAs "d" (PCon "DFunDef" (PVar "pub") (PVar "name") (PVar "pats") PWild (PVar "site") (PVar "binder")))) (EIf (EBinOp "||" (EApp (EVar "kept") (EVar "name")) (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "pats")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "constrained")))) (EVar "d") (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "pats")) (EVar "headBody")) (EVar "site")) (EVar "binder")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EApp (EVar "map") (EVar "implMethodHead")) (EVar "methods")))))) (clause ((PCon "DTest" (PVar "pub") (PVar "name") (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EVar "loc")) (EVar "headBody"))) (clause ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "params")) (EVar "loc")) (EVar "headBody"))) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EApp (EApp (EVar "map") (EVar "letBindHead")) (EVar "binds")))) (clause ((PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d")))) (EApp (EVar "go") (EVar "decl"))))
(DTypeSig false "implMethodHead" (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod")))
(DFunDef false "implMethodHead" ((PAs "m" (PCon "ImplMethod" PWild (PList) PWild))) (EVar "m"))
(DFunDef false "implMethodHead" ((PCon "ImplMethod" (PVar "name") (PVar "pats") PWild)) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EVar "pats")) (EVar "headBody")))
(DTypeSig false "letBindHead" (TyFun (TyCon "LetBind") (TyCon "LetBind")))
(DFunDef false "letBindHead" ((PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "binder"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EApp (EVar "map") (EVar "clauseHead")) (EVar "clauses"))) (EVar "site")) (EVar "binder")))
(DTypeSig false "clauseHead" (TyFun (TyCon "FunClause") (TyCon "FunClause")))
(DFunDef false "clauseHead" ((PCon "FunClause" (PVar "pats") PWild)) (EApp (EApp (EVar "FunClause") (EVar "pats")) (EVar "headBody")))
(DTypeSig true "isHeadBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isHeadBody" ((PCon "ELoc" (PVar "site") (PVar "inner"))) (EBinOp "||" (EBinOp "==" (EVar "site") (EVar "headSite")) (EApp (EVar "isHeadBody") (EVar "inner"))))
(DFunDef false "isHeadBody" (PWild) (EVar "False"))
(DTypeSig true "hasHeadBody" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "hasHeadBody" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "hasHeadBody") (EVar "inner")))
(DFunDef false "hasHeadBody" ((PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EApp (EVar "isHeadBody") (EVar "body")))
(DFunDef false "hasHeadBody" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EVar "any") (ELam ((PCon "ImplMethod" PWild PWild (PVar "body"))) (EApp (EVar "isHeadBody") (EVar "body")))) (EVar "methods")))
(DFunDef false "hasHeadBody" ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EVar "isHeadBody") (EVar "body")))
(DFunDef false "hasHeadBody" ((PCon "DProp" PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "isHeadBody") (EVar "body")))
(DFunDef false "hasHeadBody" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "any") (ELam ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "any") (ELam ((PCon "FunClause" PWild (PVar "body"))) (EApp (EVar "isHeadBody") (EVar "body")))) (EVar "clauses")))) (EVar "binds")))
(DFunDef false "hasHeadBody" ((POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false))) (EVar "False"))
(DTypeSig false "headBody" (TyCon "Expr"))
(DFunDef false "headBody" () (EApp (EApp (EVar "ELoc") (EVar "headSite")) (EApp (EVar "ELit") (EVar "LUnit"))))
(DTypeSig false "headSite" (TyCon "Loc"))
(DFunDef false "headSite" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "<declaration head>"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "ImplMethod" true) (mem "LetBind" true) (mem "Lit" true) (mem "Loc" true) (mem "Ty" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DTypeSig true "declHeads" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "declHeads" ((PVar "kept") (PVar "decls")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "declHead") (EVar "kept")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "constrainedName")) (EVar "decls"))) (EVar "omEmpty")))) (EVar "decls")))
(DTypeSig false "constrainedName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrainedName" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "constrainedName") (EVar "inner")))
(DFunDef false "constrainedName" ((PCon "DTypeSig" PWild (PVar "name") (PCon "TyConstrained" PWild PWild) PWild)) (EListLit (EVar "name")))
(DFunDef false "constrainedName" (PWild) (EListLit))
(DTypeSig false "declHead" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "declHead" ((PVar "kept") (PVar "constrained") (PVar "decl")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "go") (EVar "inner")))) (clause ((PAs "d" (PCon "DFunDef" (PVar "pub") (PVar "name") (PVar "pats") PWild (PVar "site") (PVar "binder")))) (EIf (EBinOp "||" (EApp (EVar "kept") (EVar "name")) (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "pats")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "constrained")))) (EVar "d") (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "pats")) (EVar "headBody")) (EVar "site")) (EVar "binder")) (EApp (EVar "$fallthrough") (ELit LUnit))))) (clause ((PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EApp (EMethodRef "map") (EVar "implMethodHead")) (EVar "methods")))))) (clause ((PCon "DTest" (PVar "pub") (PVar "name") (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EVar "loc")) (EVar "headBody"))) (clause ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "params")) (EVar "loc")) (EVar "headBody"))) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EApp (EApp (EMethodRef "map") (EVar "letBindHead")) (EVar "binds")))) (clause ((PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d")))) (EApp (EVar "go") (EVar "decl"))))
(DTypeSig false "implMethodHead" (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod")))
(DFunDef false "implMethodHead" ((PAs "m" (PCon "ImplMethod" PWild (PList) PWild))) (EVar "m"))
(DFunDef false "implMethodHead" ((PCon "ImplMethod" (PVar "name") (PVar "pats") PWild)) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "name")) (EVar "pats")) (EVar "headBody")))
(DTypeSig false "letBindHead" (TyFun (TyCon "LetBind") (TyCon "LetBind")))
(DFunDef false "letBindHead" ((PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "binder"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "clauseHead")) (EVar "clauses"))) (EVar "site")) (EVar "binder")))
(DTypeSig false "clauseHead" (TyFun (TyCon "FunClause") (TyCon "FunClause")))
(DFunDef false "clauseHead" ((PCon "FunClause" (PVar "pats") PWild)) (EApp (EApp (EVar "FunClause") (EVar "pats")) (EVar "headBody")))
(DTypeSig true "isHeadBody" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isHeadBody" ((PCon "ELoc" (PVar "site") (PVar "inner"))) (EBinOp "||" (EBinOp "==" (EVar "site") (EVar "headSite")) (EApp (EVar "isHeadBody") (EVar "inner"))))
(DFunDef false "isHeadBody" (PWild) (EVar "False"))
(DTypeSig true "hasHeadBody" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "hasHeadBody" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "hasHeadBody") (EVar "inner")))
(DFunDef false "hasHeadBody" ((PCon "DFunDef" PWild PWild PWild (PVar "body") PWild PWild)) (EApp (EVar "isHeadBody") (EVar "body")))
(DFunDef false "hasHeadBody" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EDictApp "any") (ELam ((PCon "ImplMethod" PWild PWild (PVar "body"))) (EApp (EVar "isHeadBody") (EVar "body")))) (EVar "methods")))
(DFunDef false "hasHeadBody" ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EVar "isHeadBody") (EVar "body")))
(DFunDef false "hasHeadBody" ((PCon "DProp" PWild PWild PWild PWild (PVar "body"))) (EApp (EVar "isHeadBody") (EVar "body")))
(DFunDef false "hasHeadBody" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EDictApp "any") (ELam ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "any") (ELam ((PCon "FunClause" PWild (PVar "body"))) (EApp (EVar "isHeadBody") (EVar "body")))) (EVar "clauses")))) (EVar "binds")))
(DFunDef false "hasHeadBody" ((POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DInterface" () false) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false))) (EVar "False"))
(DTypeSig false "headBody" (TyCon "Expr"))
(DFunDef false "headBody" () (EApp (EApp (EVar "ELoc") (EVar "headSite")) (EApp (EVar "ELit") (EVar "LUnit"))))
(DTypeSig false "headSite" (TyCon "Loc"))
(DFunDef false "headSite" () (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "<declaration head>"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
