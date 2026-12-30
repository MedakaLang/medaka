# META
source_lines=82
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-adjacent-bools: a top-level signature takes two `Bool` parameters side by side. Give each its own type, or both a record.

import frontend.ast.{Decl(..), Loc, Ty(..)}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import tools.lint_core.{
  Category(..),
  FileFacts(..),
  Finding(..),
  Fixability(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  factDeclLocs,
  mkRule,
  noFix,
}
import tools.lint_shared.{ruleNameAdjacentBools}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameAdjacentBools,
      summary =
        "signature takes two or more `Bool` parameters side by side. Give each its own type, or both a record",
      doc =
        "A call `emit True False line` does not say what is true and what is false, and swapping the two still typechecks. Declare a small sum type for each choice, or a record whose fields name them.\n\nOnly the declared parameters of a top-level signature count. A `Bool` parameter that the signature names, as in `(quiet : Bool)`, counts too, since a call does not show the name. The parameters of a function that is itself a parameter do not count: a comparison of two `Bool`s is a `Bool -> Bool -> Bool`. Neither does a signature all of whose parameters are `Bool`, which is an operation on truth values.\n\nBefore:\n  plainLinkFlags : Bool -> Bool -> String -> List String\nAfter:\n  data LinkMode = LinkMode { static : Bool, stripped : Bool }\n  plainLinkFlags : LinkMode -> String -> List String",
      category = Complexity,
      scope = Internal,
      ratchet = Baselined,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleAdjacentBools
    None

ruleAdjacentBools : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleAdjacentBools _ _ facts _ _ = flatMap boolsFinding (factDeclLocs facts)

boolsFinding : (Decl, Option Loc) -> List Finding
boolsFinding (DAttrib _ d, loc) = boolsFinding (d, loc)
boolsFinding (DTypeSig _ name ty _, loc) =
  let params = map isBoolTy (paramTys ty)
  if hasPair params && not (all identity params) then
    [
      Finding {
        rule = ruleNameAdjacentBools,
        message =
          "`\{name}` takes two `Bool`s side by side, which a call cannot tell apart. Give each its own type, or both a record",
        severity = SevWarning,
        loc = loc,
        fix = noFix,
      },
    ]
  else
    []
boolsFinding _ = []

paramTys : Ty -> List Ty
paramTys (TyFun a rest) = a :: paramTys rest
paramTys (TyConstrained _ t | TyEffect _ _ t) = paramTys t
paramTys _ = []

isBoolTy : Ty -> Bool
isBoolTy (TyNamed _ t _) = isBoolTy t
isBoolTy (TyCon { tyConName, ... }) = tyConName == "Bool"
isBoolTy _ = False

hasPair : List Bool -> Bool
hasPair (True :: True :: _) = True
hasPair (_ :: rest) = hasPair rest
hasPair [] = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" false) (mem "Ty" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameAdjacentBools" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameAdjacentBools")) (fa "summary" (ELit (LString "signature takes two or more `Bool` parameters side by side. Give each its own type, or both a record"))) (fa "doc" (ELit (LString "A call `emit True False line` does not say what is true and what is false, and swapping the two still typechecks. Declare a small sum type for each choice, or a record whose fields name them.\n\nOnly the declared parameters of a top-level signature count. A `Bool` parameter that the signature names, as in `(quiet : Bool)`, counts too, since a call does not show the name. The parameters of a function that is itself a parameter do not count: a comparison of two `Bool`s is a `Bool -> Bool -> Bool`. Neither does a signature all of whose parameters are `Bool`, which is an operation on truth values.\n\nBefore:\n  plainLinkFlags : Bool -> Bool -> String -> List String\nAfter:\n  data LinkMode = LinkMode { static : Bool, stripped : Bool }\n  plainLinkFlags : LinkMode -> String -> List String"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleAdjacentBools")) (EVar "None")))
(DTypeSig false "ruleAdjacentBools" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleAdjacentBools" (PWild PWild (PVar "facts") PWild PWild) (EApp (EApp (EVar "flatMap") (EVar "boolsFinding")) (EApp (EVar "factDeclLocs") (EVar "facts"))))
(DTypeSig false "boolsFinding" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "boolsFinding" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "boolsFinding") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "boolsFinding" ((PTuple (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) (PVar "loc"))) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "map") (EVar "isBoolTy")) (EApp (EVar "paramTys") (EVar "ty")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "hasPair") (EVar "params")) (EApp (EVar "not") (EApp (EApp (EVar "all") (EVar "identity")) (EVar "params")))) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameAdjacentBools")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes two `Bool`s side by side, which a call cannot tell apart. Give each its own type, or both a record")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix"))))) (EListLit)))))
(DFunDef false "boolsFinding" (PWild) (EListLit))
(DTypeSig false "paramTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "paramTys" ((PCon "TyFun" (PVar "a") (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "paramTys") (EVar "rest"))))
(DFunDef false "paramTys" ((POr (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyEffect" PWild PWild (PVar "t")))) (EApp (EVar "paramTys") (EVar "t")))
(DFunDef false "paramTys" (PWild) (EListLit))
(DTypeSig false "isBoolTy" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isBoolTy" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "isBoolTy") (EVar "t")))
(DFunDef false "isBoolTy" ((PRec "TyCon" ((rf "tyConName" None)) true)) (EBinOp "==" (EVar "tyConName") (ELit (LString "Bool"))))
(DFunDef false "isBoolTy" (PWild) (EVar "False"))
(DTypeSig false "hasPair" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Bool")))
(DFunDef false "hasPair" ((PCons (PCon "True") (PCons (PCon "True") PWild))) (EVar "True"))
(DFunDef false "hasPair" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasPair") (EVar "rest")))
(DFunDef false "hasPair" ((PList)) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" false) (mem "Ty" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameAdjacentBools" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameAdjacentBools")) (fa "summary" (ELit (LString "signature takes two or more `Bool` parameters side by side. Give each its own type, or both a record"))) (fa "doc" (ELit (LString "A call `emit True False line` does not say what is true and what is false, and swapping the two still typechecks. Declare a small sum type for each choice, or a record whose fields name them.\n\nOnly the declared parameters of a top-level signature count. A `Bool` parameter that the signature names, as in `(quiet : Bool)`, counts too, since a call does not show the name. The parameters of a function that is itself a parameter do not count: a comparison of two `Bool`s is a `Bool -> Bool -> Bool`. Neither does a signature all of whose parameters are `Bool`, which is an operation on truth values.\n\nBefore:\n  plainLinkFlags : Bool -> Bool -> String -> List String\nAfter:\n  data LinkMode = LinkMode { static : Bool, stripped : Bool }\n  plainLinkFlags : LinkMode -> String -> List String"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleAdjacentBools")) (EVar "None")))
(DTypeSig false "ruleAdjacentBools" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleAdjacentBools" (PWild PWild (PVar "facts") PWild PWild) (EApp (EApp (EDictApp "flatMap") (EVar "boolsFinding")) (EApp (EVar "factDeclLocs") (EVar "facts"))))
(DTypeSig false "boolsFinding" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "boolsFinding" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "boolsFinding") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "boolsFinding" ((PTuple (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) (PVar "loc"))) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EMethodRef "map") (EVar "isBoolTy")) (EApp (EVar "paramTys") (EVar "ty")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "hasPair") (EVar "params")) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EVar "identity")) (EVar "params")))) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameAdjacentBools")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes two `Bool`s side by side, which a call cannot tell apart. Give each its own type, or both a record")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix"))))) (EListLit)))))
(DFunDef false "boolsFinding" (PWild) (EListLit))
(DTypeSig false "paramTys" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "paramTys" ((PCon "TyFun" (PVar "a") (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "paramTys") (EVar "rest"))))
(DFunDef false "paramTys" ((POr (PCon "TyConstrained" PWild (PVar "t")) (PCon "TyEffect" PWild PWild (PVar "t")))) (EApp (EVar "paramTys") (EVar "t")))
(DFunDef false "paramTys" (PWild) (EListLit))
(DTypeSig false "isBoolTy" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isBoolTy" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "isBoolTy") (EVar "t")))
(DFunDef false "isBoolTy" ((PRec "TyCon" ((rf "tyConName" None)) true)) (EBinOp "==" (EVar "tyConName") (ELit (LString "Bool"))))
(DFunDef false "isBoolTy" (PWild) (EVar "False"))
(DTypeSig false "hasPair" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Bool")))
(DFunDef false "hasPair" ((PCons (PCon "True") (PCons (PCon "True") PWild))) (EVar "True"))
(DFunDef false "hasPair" ((PCons PWild (PVar "rest"))) (EApp (EVar "hasPair") (EVar "rest")))
(DFunDef false "hasPair" ((PList)) (EVar "False"))
