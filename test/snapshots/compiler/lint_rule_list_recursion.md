# META
source_lines=67
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-list-recursion: a two-clause recursion over a list that is a library function (`filter`, `any`, `find`, `each`, `zip`, …). Call the function.

import frontend.ast.{Decl}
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
import tools.lint_list_shape.{Function(..), functionsOf, libraryLoopOf}
import tools.lint_shared.{ruleNameListRecursion}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameListRecursion,
      summary =
        "recursion over a list is a library function (`filter`, `any`, `find`, `each`, `zip`, …). Call it",
      doc =
        "A function with a clause for `[]` and a clause for `x :: xs` that a library function already covers: `filter`, `filterMap`, `flatMap`, `fold`, `each`, `any`, `all`, `elem`, `find`, `findMap`, `lookup`, `count`, `sum`, `length`, `reverse`, `foldMap`, `zip` or `zipWith`. The message names the one to use. With it, a reader knows what the loop does before reading the details.\n\nA function is not reported when the second clause fits only some elements, when the recursive call changes another argument besides the list and one running result, when a branch calls the function twice, or when the rest of the list is used for something else as well. Helper functions inside another function are not checked.\n\nBefore:\n  passing : List Int -> List Int\n  passing [] = []\n  passing (x :: xs)\n    | x >= 50 = x :: passing xs\n    | otherwise = passing xs\n\n  main = println (passing [40, 50, 60])\nAfter:\n  passing : List Int -> List Int\n  passing xs = filter (>= 50) xs\n\n  main = println (passing [40, 50, 60])",
      category = Complexity,
      scope = Universal,
      ratchet = Baselined,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleListRecursion
    None

ruleListRecursion : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleListRecursion _ _ facts _ _ =
  let functions = functionsOf (factDeclLocs facts)
  flatMap (loopFinding functions) functions

-- A module that defines the library's name itself is not told to call it.
loopFinding : List Function -> Function -> List Finding
loopFinding functions f = match libraryLoopOf f
  None => []
  Some found if any (g => g.name == found) functions => []
  Some found => [
    Finding {
      rule = ruleNameListRecursion,
      message =
        "`\{f.name}` is `\{found}` written as a recursion. Call `\{found}`",
      severity = SevWarning,
      loc = f.loc,
      fix = noFix,
    },
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_list_shape") ((mem "Function" true) (mem "functionsOf" false) (mem "libraryLoopOf" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameListRecursion" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameListRecursion")) (fa "summary" (ELit (LString "recursion over a list is a library function (`filter`, `any`, `find`, `each`, `zip`, …). Call it"))) (fa "doc" (ELit (LString "A function with a clause for `[]` and a clause for `x :: xs` that a library function already covers: `filter`, `filterMap`, `flatMap`, `fold`, `each`, `any`, `all`, `elem`, `find`, `findMap`, `lookup`, `count`, `sum`, `length`, `reverse`, `foldMap`, `zip` or `zipWith`. The message names the one to use. With it, a reader knows what the loop does before reading the details.\n\nA function is not reported when the second clause fits only some elements, when the recursive call changes another argument besides the list and one running result, when a branch calls the function twice, or when the rest of the list is used for something else as well. Helper functions inside another function are not checked.\n\nBefore:\n  passing : List Int -> List Int\n  passing [] = []\n  passing (x :: xs)\n    | x >= 50 = x :: passing xs\n    | otherwise = passing xs\n\n  main = println (passing [40, 50, 60])\nAfter:\n  passing : List Int -> List Int\n  passing xs = filter (>= 50) xs\n\n  main = println (passing [40, 50, 60])"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleListRecursion")) (EVar "None")))
(DTypeSig false "ruleListRecursion" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleListRecursion" (PWild PWild (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "functions") (EApp (EVar "functionsOf") (EApp (EVar "factDeclLocs") (EVar "facts")))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "loopFinding") (EVar "functions"))) (EVar "functions")))))
(DTypeSig false "loopFinding" (TyFun (TyApp (TyCon "List") (TyCon "Function")) (TyFun (TyCon "Function") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "loopFinding" ((PVar "functions") (PVar "f")) (EMatch (EApp (EVar "libraryLoopOf") (EVar "f")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "found")) ((GBool (EApp (EApp (EVar "any") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "found")))) (EVar "functions")))) (EListLit)) (arm (PCon "Some" (PVar "found")) () (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameListRecursion")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "name"))) (ELit (LString "` is `"))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString "` written as a recursion. Call `"))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString "`")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EFieldAccess (EVar "f") "loc")) (fa "fix" (EVar "noFix"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_list_shape") ((mem "Function" true) (mem "functionsOf" false) (mem "libraryLoopOf" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameListRecursion" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameListRecursion")) (fa "summary" (ELit (LString "recursion over a list is a library function (`filter`, `any`, `find`, `each`, `zip`, …). Call it"))) (fa "doc" (ELit (LString "A function with a clause for `[]` and a clause for `x :: xs` that a library function already covers: `filter`, `filterMap`, `flatMap`, `fold`, `each`, `any`, `all`, `elem`, `find`, `findMap`, `lookup`, `count`, `sum`, `length`, `reverse`, `foldMap`, `zip` or `zipWith`. The message names the one to use. With it, a reader knows what the loop does before reading the details.\n\nA function is not reported when the second clause fits only some elements, when the recursive call changes another argument besides the list and one running result, when a branch calls the function twice, or when the rest of the list is used for something else as well. Helper functions inside another function are not checked.\n\nBefore:\n  passing : List Int -> List Int\n  passing [] = []\n  passing (x :: xs)\n    | x >= 50 = x :: passing xs\n    | otherwise = passing xs\n\n  main = println (passing [40, 50, 60])\nAfter:\n  passing : List Int -> List Int\n  passing xs = filter (>= 50) xs\n\n  main = println (passing [40, 50, 60])"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleListRecursion")) (EVar "None")))
(DTypeSig false "ruleListRecursion" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleListRecursion" (PWild PWild (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "functions") (EApp (EVar "functionsOf") (EApp (EVar "factDeclLocs") (EVar "facts")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "loopFinding") (EVar "functions"))) (EVar "functions")))))
(DTypeSig false "loopFinding" (TyFun (TyApp (TyCon "List") (TyCon "Function")) (TyFun (TyCon "Function") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "loopFinding" ((PVar "functions") (PVar "f")) (EMatch (EApp (EVar "libraryLoopOf") (EVar "f")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "found")) ((GBool (EApp (EApp (EDictApp "any") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "found")))) (EVar "functions")))) (EListLit)) (arm (PCon "Some" (PVar "found")) () (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameListRecursion")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "name"))) (ELit (LString "` is `"))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString "` written as a recursion. Call `"))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString "`")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EFieldAccess (EVar "f") "loc")) (fa "fix" (EVar "noFix"))))))))
