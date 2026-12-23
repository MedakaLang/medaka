# META
source_lines=65
stages=DESUGAR,MARK
# SOURCE
-- What another module reads of a module's declarations, as text: the part of a
-- module that a change must reach for its importers to be checked or lowered
-- again.

import frontend.ast.{Decl(..), bareDecl}
import frontend.ast_codec.{declsSExp}
import frontend.decl_heads.{declHeads}
import support.ordmap.{OrdMap, omFromNames, omEmpty, omHasKey}
import support.sexp_value.{SExp(..), renderSExp}

-- The declarations of module [mid] that another module is checked and lowered
-- against, as text that holds no location and no binder id: two sources with
-- equal text give every importer the same check.  An importer reads a type,
-- interface, effect and extern declaration whole, and the types of the
-- module's names, which the checker decides from its signatures, from the
-- body of a function that has no signature, and from any definition that
-- takes no parameter, whose being a value or not it reads
-- (`types/tc_groups.clausesDenoteValue`, which also reads a `let rec` group
-- and a signature whose context is under an effect row).  So the one body left
-- out is that of a function with a signature and parameters, of an impl method
-- with parameters, of a `test` and of a `prop`.
export
observedDecls : String -> List Decl -> String
observedDecls mid decls =
  let signed = omFromNames (flatMap signedName decls) omEmpty
  renderSExp
    (unplaced
      mid
      (declsSExp
        (filterMap
          (observedDecl signed)
          (zipDecls decls (declHeads (_ => True) decls)))))

zipDecls : List Decl -> List Decl -> List (Decl, Decl)
zipDecls (whole :: wholes) (headed :: headeds) =
  (whole, headed) :: zipDecls wholes headeds
zipDecls _ _ = []

-- What is read of a declaration, given it whole and as `declHeads` leaves it
-- with every function kept.
observedDecl : OrdMap Unit -> (Decl, Decl) -> Option Decl
observedDecl signed (whole, headed) = match bareDecl whole
  DFunDef _ name (_ :: _) _ _ _ if omHasKey name signed => None
  DLetGroup _ _ => Some whole
  _ => Some headed

signedName : Decl -> List String
signedName decl = match bareDecl decl
  DTypeSig _ name _ _ => [name]
  _ => []

-- [tree] with each location and each binder or evidence id of module [mid]
-- replaced by one atom.  `frontend.ast_codec` writes a location as a file atom
-- and four numbers, or as `z`, and an id as the module atom and a number;
-- every other list starts with its constructor's tag, a number.
unplaced : String -> SExp -> SExp
unplaced _ (SList [SAtom file, SAtom a, SAtom b, SAtom c, SAtom d])
  | not (isNumber file) && all isNumber [a, b, c, d] = SAtom "z"
unplaced mid (SList [SAtom owner, SAtom n])
  | owner == mid && isNumber n = SAtom "b"
unplaced mid (SList items) = SList (map (unplaced mid) items)
unplaced _ (atom@(SAtom _)) = atom

isNumber : String -> Bool
isNumber text = isSome (stringToInt text)
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "declHeads" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DTypeSig true "observedDecls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "observedDecls" ((PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EApp (EApp (EVar "filterMap") (EApp (EVar "observedDecl") (EVar "signed"))) (EApp (EApp (EVar "zipDecls") (EVar "decls")) (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "True"))) (EVar "decls"))))))))))
(DTypeSig false "zipDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "zipDecls" ((PCons (PVar "whole") (PVar "wholes")) (PCons (PVar "headed") (PVar "headeds"))) (EBinOp "::" (ETuple (EVar "whole") (EVar "headed")) (EApp (EApp (EVar "zipDecls") (EVar "wholes")) (EVar "headeds"))))
(DFunDef false "zipDecls" (PWild PWild) (EListLit))
(DTypeSig false "observedDecl" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Decl") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")))))
(DFunDef false "observedDecl" ((PVar "signed") (PTuple (PVar "whole") (PVar "headed"))) (EMatch (EApp (EVar "bareDecl") (EVar "whole")) (arm (PCon "DFunDef" PWild (PVar "name") (PCons PWild PWild) PWild PWild PWild) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")))) (EVar "None")) (arm (PCon "DLetGroup" PWild PWild) () (EApp (EVar "Some") (EVar "whole"))) (arm PWild () (EApp (EVar "Some") (EVar "headed")))))
(DTypeSig false "signedName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "signedName" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))
(DTypeSig false "unplaced" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyCon "SExp"))))
(DFunDef false "unplaced" (PWild (PCon "SList" (PList (PCon "SAtom" (PVar "file")) (PCon "SAtom" (PVar "a")) (PCon "SAtom" (PVar "b")) (PCon "SAtom" (PVar "c")) (PCon "SAtom" (PVar "d"))))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNumber") (EVar "file"))) (EApp (EApp (EVar "all") (EVar "isNumber")) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d")))) (EApp (EVar "SAtom") (ELit (LString "z"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unplaced" ((PVar "mid") (PCon "SList" (PList (PCon "SAtom" (PVar "owner")) (PCon "SAtom" (PVar "n"))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "owner") (EVar "mid")) (EApp (EVar "isNumber") (EVar "n"))) (EApp (EVar "SAtom") (ELit (LString "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unplaced" ((PVar "mid") (PCon "SList" (PVar "items"))) (EApp (EVar "SList") (EApp (EApp (EVar "map") (EApp (EVar "unplaced") (EVar "mid"))) (EVar "items"))))
(DFunDef false "unplaced" (PWild (PAs "atom" (PCon "SAtom" PWild))) (EVar "atom"))
(DTypeSig false "isNumber" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNumber" ((PVar "text")) (EApp (EVar "isSome") (EApp (EVar "stringToInt") (EVar "text"))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "declHeads" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "renderSExp" false))))
(DTypeSig true "observedDecls" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "observedDecls" ((PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "signedName")) (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "renderSExp") (EApp (EApp (EVar "unplaced") (EVar "mid")) (EApp (EVar "declsSExp") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "observedDecl") (EVar "signed"))) (EApp (EApp (EVar "zipDecls") (EVar "decls")) (EApp (EApp (EVar "declHeads") (ELam (PWild) (EVar "True"))) (EVar "decls"))))))))))
(DTypeSig false "zipDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyCon "Decl"))))))
(DFunDef false "zipDecls" ((PCons (PVar "whole") (PVar "wholes")) (PCons (PVar "headed") (PVar "headeds"))) (EBinOp "::" (ETuple (EVar "whole") (EVar "headed")) (EApp (EApp (EVar "zipDecls") (EVar "wholes")) (EVar "headeds"))))
(DFunDef false "zipDecls" (PWild PWild) (EListLit))
(DTypeSig false "observedDecl" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "Decl") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Decl")))))
(DFunDef false "observedDecl" ((PVar "signed") (PTuple (PVar "whole") (PVar "headed"))) (EMatch (EApp (EVar "bareDecl") (EVar "whole")) (arm (PCon "DFunDef" PWild (PVar "name") (PCons PWild PWild) PWild PWild PWild) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "signed")))) (EVar "None")) (arm (PCon "DLetGroup" PWild PWild) () (EApp (EVar "Some") (EVar "whole"))) (arm PWild () (EApp (EVar "Some") (EVar "headed")))))
(DTypeSig false "signedName" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "signedName" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "name") PWild PWild) () (EListLit (EVar "name"))) (arm PWild () (EListLit))))
(DTypeSig false "unplaced" (TyFun (TyCon "String") (TyFun (TyCon "SExp") (TyCon "SExp"))))
(DFunDef false "unplaced" (PWild (PCon "SList" (PList (PCon "SAtom" (PVar "file")) (PCon "SAtom" (PVar "a")) (PCon "SAtom" (PVar "b")) (PCon "SAtom" (PVar "c")) (PCon "SAtom" (PVar "d"))))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNumber") (EVar "file"))) (EApp (EApp (EDictApp "all") (EVar "isNumber")) (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d")))) (EApp (EVar "SAtom") (ELit (LString "z"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unplaced" ((PVar "mid") (PCon "SList" (PList (PCon "SAtom" (PVar "owner")) (PCon "SAtom" (PVar "n"))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "owner") (EVar "mid")) (EApp (EVar "isNumber") (EVar "n"))) (EApp (EVar "SAtom") (ELit (LString "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unplaced" ((PVar "mid") (PCon "SList" (PVar "items"))) (EApp (EVar "SList") (EApp (EApp (EMethodRef "map") (EApp (EVar "unplaced") (EVar "mid"))) (EVar "items"))))
(DFunDef false "unplaced" (PWild (PAs "atom" (PCon "SAtom" PWild))) (EVar "atom"))
(DTypeSig false "isNumber" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isNumber" ((PVar "text")) (EApp (EVar "isSome") (EApp (EVar "stringToInt") (EVar "text"))))
