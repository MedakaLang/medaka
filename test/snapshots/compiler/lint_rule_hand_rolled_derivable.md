# META
source_lines=188
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-hand-rolled-derivable: hand-written Eq/Ord/Debug impl that could be `deriving` (STYLE §6).

import frontend.ast.{
  Decl(..), Expr(..), ImplMethod(..), Lit(..), Loc(..), Ns(..), Pat(..),
  TabKey(..), Ty(..), stripLocE, stripLocP
}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import support.util.{contains, listLen, reverseL, zipL}
import frontend.exhaust.{Oracle, oGetCtors}
import tools.lint_core.{
  Category(..),
  FileFacts(..),
  Finding(..),
  Fixability(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex(..),
  mkRule,
  factOracle,
  noFix,
  factDeclLocs,
}
import tools.lint_shared.{
  isStdlibFile,
  ruleNameDerivable,
  tyHeadName,
}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameDerivable,
      summary =
        "hand-written Eq/Ord/Debug impl that could be `deriving` (STYLE §6)",
      doc =
        "A hand-written `Eq`, `Ord` or `Debug` impl that does exactly what `deriving` would generate is code that can drift from the type. Derive it instead. An impl that does anything else, such as an order of its own, is not reported.\n\nBefore:\n  impl Eq Color where\n    eq Red Red = True\n    eq Green Green = True\n    eq _ _ = False\nAfter:\n  data Color = Red | Green deriving (Eq)",
      category = Style,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleDerivable
    None

-- ── rule: hand-rolled-derivable (STYLE §6) ────────────────────────────────────
-- A `DImpl` for Eq/Ord/Debug over a single named (TyCon-headed) type.  DImpl
-- carries no loc, so loc = None.
derivableIfaces : List String
derivableIfaces = ["Eq", "Ord", "Debug"]

-- Skip stdlib-owned files entirely: every hand-written `impl Eq/Ord/Debug` in
-- the stdlib is legitimate (a primitive with no `data` decl to derive from, the
-- `Ordering` Eq-ctor/Eq-class clash, a non-structural container instance, or a bootstrap-prelude type).  For
-- USER code we additionally require the type to have a `data`/`record`
-- declaration whose constructors are visible in the linted file (`oGetCtors`
-- returns `Some`) — a primitive has none, so `impl Eq for Int` is never flagged.
ruleDerivable : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleDerivable _ path facts _ _
  | isStdlibFile facts path = []
  | otherwise =
    let orc = factOracle facts
    flatMap (derivableDeclL orc) (factDeclLocs facts)

derivableDeclL : Oracle -> (Decl, Option Loc) -> List Finding
derivableDeclL orc (d, loc) = derivableDecl orc loc d

derivableDecl : Oracle -> Option Loc -> Decl -> List Finding
derivableDecl orc loc x0 = go x0
  where
    go (DImpl { iface, tys, methods, ... })
      | all (writesDerivedClause iface) methods = derivableHit orc loc iface tys
    go (DAttrib _ d) = go d
    go _ = []

-- Whether a clause is one `deriving` writes, up to spelling.  An impl with any
-- other clause may differ from the derived one on purpose: an order that is not
-- the declaration's, an equality that ignores a field, a `debug` that is
-- `display`.
writesDerivedClause : String -> ImplMethod -> Bool
writesDerivedClause "Eq" (ImplMethod name [p, q] body) =
  elem name ["eq", "=="]
    && derivedEqClause (stripLocP p) (stripLocP q) (stripLocE body)
writesDerivedClause "Ord" (ImplMethod "compare" [p, q] body) = match (
  ctorVars (stripLocP p),
  ctorVars (stripLocP q),
)
  (Some (c, [a]), Some (d, [b])) => c == d && comparesVars "compare" a b body
  _ => False
writesDerivedClause "Debug" (ImplMethod "debug" [p] body) = match (
  ctorVars (stripLocP p),
  stripLocE body,
)
  (Some (c, []), ELit (LString s)) => s == c
  _ => False
writesDerivedClause _ _ = False

derivedEqClause : Pat -> Pat -> Expr -> Bool
derivedEqClause PWild PWild body = isBoolCtor "False" body
derivedEqClause p q body = match (ctorVars p, ctorVars q)
  (Some (c, []), Some (d, [])) if c == d => isBoolCtor "True" body
  (Some (c, xs), Some (d, ys)) if c == d && listLen xs == listLen ys =>
    comparesFields (reverseL (zipL xs ys)) body
  _ => False

isBoolCtor : String -> Expr -> Bool
isBoolCtor name (EVar n) = n == name
isBoolCtor _ _ = False

-- `x1 == y1 && … && xn == yn` over [pairs], the last field first.
comparesFields : List (String, String) -> Expr -> Bool
comparesFields [(x, y)] e = comparesVars "eq" x y e
comparesFields ((x, y) :: rest) e = match stripLocE e
  EBinOp "&&" before last _ =>
    comparesVars "eq" x y last && comparesFields rest before
  _ => False
comparesFields [] _ = False

comparesVars : String -> String -> String -> Expr -> Bool
comparesVars method x y e = match stripLocE e
  EBinOp "==" a b _ => method == "eq" && isVar x a && isVar y b
  EApp f b => match stripLocE f
    EApp g a => isVar method g && isVar x a && isVar y b
    _ => False
  _ => False

isVar : String -> Expr -> Bool
isVar x e = match stripLocE e
  EVar n => n == x
  _ => False

-- A constructor pattern whose arguments are all plain variables.
ctorVars : Pat -> Option (String, List String)
ctorVars (PCon c _ args) =
  map (xs => (c, xs)) (traverse (varName << stripLocP) args)
ctorVars _ = None

varName : Pat -> Option String
varName (PVar x _ _) = Some x
varName _ = None

derivableHit : Oracle -> Option Loc -> String -> List Ty -> List Finding
derivableHit orc loc iface tys
  | contains iface derivableIfaces = match singleNamedType tys
    Some tyName =>
      if hasUserDataDecl orc tyName then
        [
          Finding {
            rule = ruleNameDerivable,
            message =
              "hand-written `impl \{iface}` for '\{tyName}' — use `deriving (\{iface})`",
            severity = SevWarning,
            loc = loc,
            fix = noFix,
          },
        ]
      else
        []
    None => []
  | otherwise = []

-- the type has a `data`/`record` declaration (with constructors) visible in the
-- linted file — so `deriving` is actually available for it.  Primitive types
-- (Int/Float/Bool/String/Char/Unit/Array) have no such decl → `oGetCtors` = None.
-- This oracle is built from ONE file's raw decls with no identity-stamping
-- pass in the loop, so the key is bare BY CONSTRUCTION on both the write and
-- read side — `TkBare NsType tyName` directly, rather than routed through
-- `tabKeyOf`'s origin dance (which would land in the same place, since
-- `mkIdent _ OriginUnresolved _ = None`, but naming it directly keeps this
-- module out of the #1110 OriginUnresolved ratchet).
hasUserDataDecl : Oracle -> String -> Bool
hasUserDataDecl orc tyName = isSome (oGetCtors orc (TkBare NsType tyName))

-- the head type name iff `tys` is exactly one TyCon-headed type
singleNamedType : List Ty -> Option String
singleNamedType [t] = tyHeadName t
singleNamedType _ = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "ImplMethod" true) (mem "Lit" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "TabKey" true) (mem "Ty" true) (mem "stripLocE" false) (mem "stripLocP" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "reverseL" false) (mem "zipL" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false) (mem "oGetCtors" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" true) (mem "mkRule" false) (mem "factOracle" false) (mem "noFix" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "isStdlibFile" false) (mem "ruleNameDerivable" false) (mem "tyHeadName" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDerivable")) (fa "summary" (ELit (LString "hand-written Eq/Ord/Debug impl that could be `deriving` (STYLE §6)"))) (fa "doc" (ELit (LString "A hand-written `Eq`, `Ord` or `Debug` impl that does exactly what `deriving` would generate is code that can drift from the type. Derive it instead. An impl that does anything else, such as an order of its own, is not reported.\n\nBefore:\n  impl Eq Color where\n    eq Red Red = True\n    eq Green Green = True\n    eq _ _ = False\nAfter:\n  data Color = Red | Green deriving (Eq)"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleDerivable")) (EVar "None")))
(DTypeSig false "derivableIfaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "derivableIfaces" () (EListLit (ELit (LString "Eq")) (ELit (LString "Ord")) (ELit (LString "Debug"))))
(DTypeSig false "ruleDerivable" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleDerivable" (PWild (PVar "path") (PVar "facts") PWild PWild) (EIf (EApp (EApp (EVar "isStdlibFile") (EVar "facts")) (EVar "path")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "orc") (EApp (EVar "factOracle") (EVar "facts"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "derivableDeclL") (EVar "orc"))) (EApp (EVar "factDeclLocs") (EVar "facts"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "derivableDeclL" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "derivableDeclL" ((PVar "orc") (PTuple (PVar "d") (PVar "loc"))) (EApp (EApp (EApp (EVar "derivableDecl") (EVar "orc")) (EVar "loc")) (EVar "d")))
(DTypeSig false "derivableDecl" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "derivableDecl" ((PVar "orc") (PVar "loc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None)) true)) (EIf (EApp (EApp (EVar "all") (EApp (EVar "writesDerivedClause") (EVar "iface"))) (EVar "methods")) (EApp (EApp (EApp (EApp (EVar "derivableHit") (EVar "orc")) (EVar "loc")) (EVar "iface")) (EVar "tys")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "writesDerivedClause" (TyFun (TyCon "String") (TyFun (TyCon "ImplMethod") (TyCon "Bool"))))
(DFunDef false "writesDerivedClause" ((PLit (LString "Eq")) (PCon "ImplMethod" (PVar "name") (PList (PVar "p") (PVar "q")) (PVar "body"))) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "name")) (EListLit (ELit (LString "eq")) (ELit (LString "==")))) (EApp (EApp (EApp (EVar "derivedEqClause") (EApp (EVar "stripLocP") (EVar "p"))) (EApp (EVar "stripLocP") (EVar "q"))) (EApp (EVar "stripLocE") (EVar "body")))))
(DFunDef false "writesDerivedClause" ((PLit (LString "Ord")) (PCon "ImplMethod" (PLit (LString "compare")) (PList (PVar "p") (PVar "q")) (PVar "body"))) (EMatch (ETuple (EApp (EVar "ctorVars") (EApp (EVar "stripLocP") (EVar "p"))) (EApp (EVar "ctorVars") (EApp (EVar "stripLocP") (EVar "q")))) (arm (PTuple (PCon "Some" (PTuple (PVar "c") (PList (PVar "a")))) (PCon "Some" (PTuple (PVar "d") (PList (PVar "b"))))) () (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "d")) (EApp (EApp (EApp (EApp (EVar "comparesVars") (ELit (LString "compare"))) (EVar "a")) (EVar "b")) (EVar "body")))) (arm PWild () (EVar "False"))))
(DFunDef false "writesDerivedClause" ((PLit (LString "Debug")) (PCon "ImplMethod" (PLit (LString "debug")) (PList (PVar "p")) (PVar "body"))) (EMatch (ETuple (EApp (EVar "ctorVars") (EApp (EVar "stripLocP") (EVar "p"))) (EApp (EVar "stripLocE") (EVar "body"))) (arm (PTuple (PCon "Some" (PTuple (PVar "c") (PList))) (PCon "ELit" (PCon "LString" (PVar "s")))) () (EBinOp "==" (EVar "s") (EVar "c"))) (arm PWild () (EVar "False"))))
(DFunDef false "writesDerivedClause" (PWild PWild) (EVar "False"))
(DTypeSig false "derivedEqClause" (TyFun (TyCon "Pat") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "derivedEqClause" ((PCon "PWild") (PCon "PWild") (PVar "body")) (EApp (EApp (EVar "isBoolCtor") (ELit (LString "False"))) (EVar "body")))
(DFunDef false "derivedEqClause" ((PVar "p") (PVar "q") (PVar "body")) (EMatch (ETuple (EApp (EVar "ctorVars") (EVar "p")) (EApp (EVar "ctorVars") (EVar "q"))) (arm (PTuple (PCon "Some" (PTuple (PVar "c") (PList))) (PCon "Some" (PTuple (PVar "d") (PList)))) ((GBool (EBinOp "==" (EVar "c") (EVar "d")))) (EApp (EApp (EVar "isBoolCtor") (ELit (LString "True"))) (EVar "body"))) (arm (PTuple (PCon "Some" (PTuple (PVar "c") (PVar "xs"))) (PCon "Some" (PTuple (PVar "d") (PVar "ys")))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "d")) (EBinOp "==" (EApp (EVar "listLen") (EVar "xs")) (EApp (EVar "listLen") (EVar "ys")))))) (EApp (EApp (EVar "comparesFields") (EApp (EVar "reverseL") (EApp (EApp (EVar "zipL") (EVar "xs")) (EVar "ys")))) (EVar "body"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isBoolCtor" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isBoolCtor" ((PVar "name") (PCon "EVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EVar "name")))
(DFunDef false "isBoolCtor" (PWild PWild) (EVar "False"))
(DTypeSig false "comparesFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "comparesFields" ((PList (PTuple (PVar "x") (PVar "y"))) (PVar "e")) (EApp (EApp (EApp (EApp (EVar "comparesVars") (ELit (LString "eq"))) (EVar "x")) (EVar "y")) (EVar "e")))
(DFunDef false "comparesFields" ((PCons (PTuple (PVar "x") (PVar "y")) (PVar "rest")) (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "&&")) (PVar "before") (PVar "last") PWild) () (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "comparesVars") (ELit (LString "eq"))) (EVar "x")) (EVar "y")) (EVar "last")) (EApp (EApp (EVar "comparesFields") (EVar "rest")) (EVar "before")))) (arm PWild () (EVar "False"))))
(DFunDef false "comparesFields" ((PList) PWild) (EVar "False"))
(DTypeSig false "comparesVars" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))))
(DFunDef false "comparesVars" ((PVar "method") (PVar "x") (PVar "y") (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "==")) (PVar "a") (PVar "b") PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "method") (ELit (LString "eq"))) (EApp (EApp (EVar "isVar") (EVar "x")) (EVar "a"))) (EApp (EApp (EVar "isVar") (EVar "y")) (EVar "b")))) (arm (PCon "EApp" (PVar "f") (PVar "b")) () (EMatch (EApp (EVar "stripLocE") (EVar "f")) (arm (PCon "EApp" (PVar "g") (PVar "a")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "isVar") (EVar "method")) (EVar "g")) (EApp (EApp (EVar "isVar") (EVar "x")) (EVar "a"))) (EApp (EApp (EVar "isVar") (EVar "y")) (EVar "b")))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isVar" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isVar" ((PVar "x") (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "==" (EVar "n") (EVar "x"))) (arm PWild () (EVar "False"))))
(DTypeSig false "ctorVars" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorVars" ((PCon "PCon" (PVar "c") PWild (PVar "args"))) (EApp (EApp (EVar "map") (ELam ((PVar "xs")) (ETuple (EVar "c") (EVar "xs")))) (EApp (EApp (EVar "traverse") (EBinOp "<<" (EVar "varName") (EVar "stripLocP"))) (EVar "args"))))
(DFunDef false "ctorVars" (PWild) (EVar "None"))
(DTypeSig false "varName" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "varName" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "varName" (PWild) (EVar "None"))
(DTypeSig false "derivableHit" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "derivableHit" ((PVar "orc") (PVar "loc") (PVar "iface") (PVar "tys")) (EIf (EApp (EApp (EVar "contains") (EVar "iface")) (EVar "derivableIfaces")) (EMatch (EApp (EVar "singleNamedType") (EVar "tys")) (arm (PCon "Some" (PVar "tyName")) () (EIf (EApp (EApp (EVar "hasUserDataDecl") (EVar "orc")) (EVar "tyName")) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDerivable")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "hand-written `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` for '"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "' — use `deriving ("))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ")`")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix"))))) (EListLit))) (arm (PCon "None") () (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hasUserDataDecl" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasUserDataDecl" ((PVar "orc") (PVar "tyName")) (EApp (EVar "isSome") (EApp (EApp (EVar "oGetCtors") (EVar "orc")) (EApp (EApp (EVar "TkBare") (EVar "NsType")) (EVar "tyName")))))
(DTypeSig false "singleNamedType" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "singleNamedType" ((PList (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "singleNamedType" (PWild) (EVar "None"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "ImplMethod" true) (mem "Lit" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "TabKey" true) (mem "Ty" true) (mem "stripLocE" false) (mem "stripLocP" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "reverseL" false) (mem "zipL" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "Oracle" false) (mem "oGetCtors" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" true) (mem "mkRule" false) (mem "factOracle" false) (mem "noFix" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "isStdlibFile" false) (mem "ruleNameDerivable" false) (mem "tyHeadName" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDerivable")) (fa "summary" (ELit (LString "hand-written Eq/Ord/Debug impl that could be `deriving` (STYLE §6)"))) (fa "doc" (ELit (LString "A hand-written `Eq`, `Ord` or `Debug` impl that does exactly what `deriving` would generate is code that can drift from the type. Derive it instead. An impl that does anything else, such as an order of its own, is not reported.\n\nBefore:\n  impl Eq Color where\n    eq Red Red = True\n    eq Green Green = True\n    eq _ _ = False\nAfter:\n  data Color = Red | Green deriving (Eq)"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleDerivable")) (EVar "None")))
(DTypeSig false "derivableIfaces" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "derivableIfaces" () (EListLit (ELit (LString "Eq")) (ELit (LString "Ord")) (ELit (LString "Debug"))))
(DTypeSig false "ruleDerivable" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleDerivable" (PWild (PVar "path") (PVar "facts") PWild PWild) (EIf (EApp (EApp (EVar "isStdlibFile") (EVar "facts")) (EVar "path")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "orc") (EApp (EVar "factOracle") (EVar "facts"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "derivableDeclL") (EVar "orc"))) (EApp (EVar "factDeclLocs") (EVar "facts"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "derivableDeclL" (TyFun (TyCon "Oracle") (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "derivableDeclL" ((PVar "orc") (PTuple (PVar "d") (PVar "loc"))) (EApp (EApp (EApp (EVar "derivableDecl") (EVar "orc")) (EVar "loc")) (EVar "d")))
(DTypeSig false "derivableDecl" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "derivableDecl" ((PVar "orc") (PVar "loc") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "methods" None)) true)) (EIf (EApp (EApp (EDictApp "all") (EApp (EVar "writesDerivedClause") (EVar "iface"))) (EVar "methods")) (EApp (EApp (EApp (EApp (EVar "derivableHit") (EVar "orc")) (EVar "loc")) (EVar "iface")) (EVar "tys")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "writesDerivedClause" (TyFun (TyCon "String") (TyFun (TyCon "ImplMethod") (TyCon "Bool"))))
(DFunDef false "writesDerivedClause" ((PLit (LString "Eq")) (PCon "ImplMethod" (PVar "name") (PList (PVar "p") (PVar "q")) (PVar "body"))) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "name")) (EListLit (ELit (LString "eq")) (ELit (LString "==")))) (EApp (EApp (EApp (EVar "derivedEqClause") (EApp (EVar "stripLocP") (EVar "p"))) (EApp (EVar "stripLocP") (EVar "q"))) (EApp (EVar "stripLocE") (EVar "body")))))
(DFunDef false "writesDerivedClause" ((PLit (LString "Ord")) (PCon "ImplMethod" (PLit (LString "compare")) (PList (PVar "p") (PVar "q")) (PVar "body"))) (EMatch (ETuple (EApp (EVar "ctorVars") (EApp (EVar "stripLocP") (EVar "p"))) (EApp (EVar "ctorVars") (EApp (EVar "stripLocP") (EVar "q")))) (arm (PTuple (PCon "Some" (PTuple (PVar "c") (PList (PVar "a")))) (PCon "Some" (PTuple (PVar "d") (PList (PVar "b"))))) () (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "d")) (EApp (EApp (EApp (EApp (EVar "comparesVars") (ELit (LString "compare"))) (EVar "a")) (EVar "b")) (EVar "body")))) (arm PWild () (EVar "False"))))
(DFunDef false "writesDerivedClause" ((PLit (LString "Debug")) (PCon "ImplMethod" (PLit (LString "debug")) (PList (PVar "p")) (PVar "body"))) (EMatch (ETuple (EApp (EVar "ctorVars") (EApp (EVar "stripLocP") (EVar "p"))) (EApp (EVar "stripLocE") (EVar "body"))) (arm (PTuple (PCon "Some" (PTuple (PVar "c") (PList))) (PCon "ELit" (PCon "LString" (PVar "s")))) () (EBinOp "==" (EVar "s") (EVar "c"))) (arm PWild () (EVar "False"))))
(DFunDef false "writesDerivedClause" (PWild PWild) (EVar "False"))
(DTypeSig false "derivedEqClause" (TyFun (TyCon "Pat") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "derivedEqClause" ((PCon "PWild") (PCon "PWild") (PVar "body")) (EApp (EApp (EVar "isBoolCtor") (ELit (LString "False"))) (EVar "body")))
(DFunDef false "derivedEqClause" ((PVar "p") (PVar "q") (PVar "body")) (EMatch (ETuple (EApp (EVar "ctorVars") (EVar "p")) (EApp (EVar "ctorVars") (EVar "q"))) (arm (PTuple (PCon "Some" (PTuple (PVar "c") (PList))) (PCon "Some" (PTuple (PVar "d") (PList)))) ((GBool (EBinOp "==" (EVar "c") (EVar "d")))) (EApp (EApp (EVar "isBoolCtor") (ELit (LString "True"))) (EVar "body"))) (arm (PTuple (PCon "Some" (PTuple (PVar "c") (PVar "xs"))) (PCon "Some" (PTuple (PVar "d") (PVar "ys")))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "c") (EVar "d")) (EBinOp "==" (EApp (EVar "listLen") (EVar "xs")) (EApp (EVar "listLen") (EVar "ys")))))) (EApp (EApp (EVar "comparesFields") (EApp (EVar "reverseL") (EApp (EApp (EVar "zipL") (EVar "xs")) (EVar "ys")))) (EVar "body"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isBoolCtor" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isBoolCtor" ((PVar "name") (PCon "EVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EVar "name")))
(DFunDef false "isBoolCtor" (PWild PWild) (EVar "False"))
(DTypeSig false "comparesFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "comparesFields" ((PList (PTuple (PVar "x") (PVar "y"))) (PVar "e")) (EApp (EApp (EApp (EApp (EVar "comparesVars") (ELit (LString "eq"))) (EVar "x")) (EVar "y")) (EVar "e")))
(DFunDef false "comparesFields" ((PCons (PTuple (PVar "x") (PVar "y")) (PVar "rest")) (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "&&")) (PVar "before") (PVar "last") PWild) () (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "comparesVars") (ELit (LString "eq"))) (EVar "x")) (EVar "y")) (EVar "last")) (EApp (EApp (EVar "comparesFields") (EVar "rest")) (EVar "before")))) (arm PWild () (EVar "False"))))
(DFunDef false "comparesFields" ((PList) PWild) (EVar "False"))
(DTypeSig false "comparesVars" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))))
(DFunDef false "comparesVars" ((PVar "method") (PVar "x") (PVar "y") (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" (PLit (LString "==")) (PVar "a") (PVar "b") PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "method") (ELit (LString "eq"))) (EApp (EApp (EVar "isVar") (EVar "x")) (EVar "a"))) (EApp (EApp (EVar "isVar") (EVar "y")) (EVar "b")))) (arm (PCon "EApp" (PVar "f") (PVar "b")) () (EMatch (EApp (EVar "stripLocE") (EVar "f")) (arm (PCon "EApp" (PVar "g") (PVar "a")) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "isVar") (EVar "method")) (EVar "g")) (EApp (EApp (EVar "isVar") (EVar "x")) (EVar "a"))) (EApp (EApp (EVar "isVar") (EVar "y")) (EVar "b")))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isVar" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isVar" ((PVar "x") (PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EVar" (PVar "n")) () (EBinOp "==" (EVar "n") (EVar "x"))) (arm PWild () (EVar "False"))))
(DTypeSig false "ctorVars" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ctorVars" ((PCon "PCon" (PVar "c") PWild (PVar "args"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "xs")) (ETuple (EVar "c") (EVar "xs")))) (EApp (EApp (EMethodRef "traverse") (EBinOp "<<" (EVar "varName") (EVar "stripLocP"))) (EVar "args"))))
(DFunDef false "ctorVars" (PWild) (EVar "None"))
(DTypeSig false "varName" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "varName" ((PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "varName" (PWild) (EVar "None"))
(DTypeSig false "derivableHit" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "derivableHit" ((PVar "orc") (PVar "loc") (PVar "iface") (PVar "tys")) (EIf (EApp (EApp (EVar "contains") (EVar "iface")) (EVar "derivableIfaces")) (EMatch (EApp (EVar "singleNamedType") (EVar "tys")) (arm (PCon "Some" (PVar "tyName")) () (EIf (EApp (EApp (EVar "hasUserDataDecl") (EVar "orc")) (EVar "tyName")) (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDerivable")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "hand-written `impl ")) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "` for '"))) (EApp (EVar "$core.display") (EVar "tyName"))) (ELit (LString "' — use `deriving ("))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ")`")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix"))))) (EListLit))) (arm (PCon "None") () (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hasUserDataDecl" (TyFun (TyCon "Oracle") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasUserDataDecl" ((PVar "orc") (PVar "tyName")) (EApp (EVar "isSome") (EApp (EApp (EVar "oGetCtors") (EVar "orc")) (EApp (EApp (EVar "TkBare") (EVar "NsType")) (EVar "tyName")))))
(DTypeSig false "singleNamedType" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "singleNamedType" ((PList (PVar "t"))) (EApp (EVar "tyHeadName") (EVar "t")))
(DFunDef false "singleNamedType" (PWild) (EVar "None"))
