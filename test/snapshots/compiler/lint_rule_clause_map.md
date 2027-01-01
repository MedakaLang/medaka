# META
source_lines=70
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-clause-map: a two-clause `[]`/`(x :: xs)` recursion that is a hand-written `map` (suggest-only).

import frontend.ast.{
  Loc(..),
  Expr(..),
  Decl(..),
}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import tools.printer.{exprToString}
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
  mkRule,
  noFix,
  factDeclLocs,
}
import tools.lint_list_shape.{Function(..), clauseMapFnOf, functionsOf}
import tools.lint_shared.{ruleNameClauseMap}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameClauseMap,
      summary =
        "two-clause `[]`/`(x :: xs)` recursion that conses a per-element transform onto the recursive call — a hand-written `map` (suggest-only)",
      doc =
        "A function with a clause for `[]` and a clause for `x :: xs` that applies one function to each element and calls itself on the rest. That is `map`.\n\nBefore:\n  double : Int -> Int\n  double n = n * 2\n\n  doubleAll : List Int -> List Int\n  doubleAll [] = []\n  doubleAll (x :: xs) = double x :: doubleAll xs\n\n  main = println (doubleAll [1, 2, 3])\nAfter:\n  double : Int -> Int\n  double n = n * 2\n\n  doubleAll : List Int -> List Int\n  doubleAll xs = map double xs\n\n  main = println (doubleAll [1, 2, 3])",
      category = Style,
      scope = Universal,
      ratchet = Baselined,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleClauseMap
    None

ruleClauseMap : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleClauseMap _ _ facts _ _ =
  flatMap clauseMapHit (functionsOf (factDeclLocs facts))

clauseMapHit : Function -> List Finding
clauseMapHit f = match clauseMapFnOf f
  None => []
  Some g => [clauseMapFinding f.name g f.loc]

clauseMapFinding : String -> Expr -> Option Loc -> Finding
clauseMapFinding name g loc = Finding {
  rule = ruleNameClauseMap,
  message =
    "'\{name}' is a hand-written list map ('[]'/'(x :: xs)' clauses consing a per-element transform onto the recursive call). Rewrite as '\{exprToString (EApp (EVar "map") g)}' (suggest-only)",
  severity = SevWarning,
  loc = loc,
  fix = noFix,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_list_shape") ((mem "Function" true) (mem "clauseMapFnOf" false) (mem "functionsOf" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameClauseMap" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameClauseMap")) (fa "summary" (ELit (LString "two-clause `[]`/`(x :: xs)` recursion that conses a per-element transform onto the recursive call — a hand-written `map` (suggest-only)"))) (fa "doc" (ELit (LString "A function with a clause for `[]` and a clause for `x :: xs` that applies one function to each element and calls itself on the rest. That is `map`.\n\nBefore:\n  double : Int -> Int\n  double n = n * 2\n\n  doubleAll : List Int -> List Int\n  doubleAll [] = []\n  doubleAll (x :: xs) = double x :: doubleAll xs\n\n  main = println (doubleAll [1, 2, 3])\nAfter:\n  double : Int -> Int\n  double n = n * 2\n\n  doubleAll : List Int -> List Int\n  doubleAll xs = map double xs\n\n  main = println (doubleAll [1, 2, 3])"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleClauseMap")) (EVar "None")))
(DTypeSig false "ruleClauseMap" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleClauseMap" (PWild PWild (PVar "facts") PWild PWild) (EApp (EApp (EVar "flatMap") (EVar "clauseMapHit")) (EApp (EVar "functionsOf") (EApp (EVar "factDeclLocs") (EVar "facts")))))
(DTypeSig false "clauseMapHit" (TyFun (TyCon "Function") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "clauseMapHit" ((PVar "f")) (EMatch (EApp (EVar "clauseMapFnOf") (EVar "f")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "g")) () (EListLit (EApp (EApp (EApp (EVar "clauseMapFinding") (EFieldAccess (EVar "f") "name")) (EVar "g")) (EFieldAccess (EVar "f") "loc"))))))
(DTypeSig false "clauseMapFinding" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Finding")))))
(DFunDef false "clauseMapFinding" ((PVar "name") (PVar "g") (PVar "loc")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameClauseMap")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is a hand-written list map ('[]'/'(x :: xs)' clauses consing a per-element transform onto the recursive call). Rewrite as '"))) (EApp (EVar "$core.display") (EApp (EVar "exprToString") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (ELit (LString "map")))) (EVar "g"))))) (ELit (LString "' (suggest-only)")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_list_shape") ((mem "Function" true) (mem "clauseMapFnOf" false) (mem "functionsOf" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameClauseMap" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameClauseMap")) (fa "summary" (ELit (LString "two-clause `[]`/`(x :: xs)` recursion that conses a per-element transform onto the recursive call — a hand-written `map` (suggest-only)"))) (fa "doc" (ELit (LString "A function with a clause for `[]` and a clause for `x :: xs` that applies one function to each element and calls itself on the rest. That is `map`.\n\nBefore:\n  double : Int -> Int\n  double n = n * 2\n\n  doubleAll : List Int -> List Int\n  doubleAll [] = []\n  doubleAll (x :: xs) = double x :: doubleAll xs\n\n  main = println (doubleAll [1, 2, 3])\nAfter:\n  double : Int -> Int\n  double n = n * 2\n\n  doubleAll : List Int -> List Int\n  doubleAll xs = map double xs\n\n  main = println (doubleAll [1, 2, 3])"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleClauseMap")) (EVar "None")))
(DTypeSig false "ruleClauseMap" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleClauseMap" (PWild PWild (PVar "facts") PWild PWild) (EApp (EApp (EDictApp "flatMap") (EVar "clauseMapHit")) (EApp (EVar "functionsOf") (EApp (EVar "factDeclLocs") (EVar "facts")))))
(DTypeSig false "clauseMapHit" (TyFun (TyCon "Function") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "clauseMapHit" ((PVar "f")) (EMatch (EApp (EVar "clauseMapFnOf") (EVar "f")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "g")) () (EListLit (EApp (EApp (EApp (EVar "clauseMapFinding") (EFieldAccess (EVar "f") "name")) (EVar "g")) (EFieldAccess (EVar "f") "loc"))))))
(DTypeSig false "clauseMapFinding" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Finding")))))
(DFunDef false "clauseMapFinding" ((PVar "name") (PVar "g") (PVar "loc")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameClauseMap")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is a hand-written list map ('[]'/'(x :: xs)' clauses consing a per-element transform onto the recursive call). Rewrite as '"))) (EApp (EVar "$core.display") (EApp (EVar "exprToString") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (ELit (LString "map")))) (EVar "g"))))) (ELit (LString "' (suggest-only)")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
