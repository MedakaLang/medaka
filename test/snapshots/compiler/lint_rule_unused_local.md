# META
source_lines=64
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-unused-local: a `let` or `<-` binder that nothing reads. Delete the binding, or use it; rename it `_name`, or drop the binder, to say it is intentionally unused.

import driver.diagnostics.{Severity(..)}
import frontend.ast.{Decl}
import frontend.parser.{Positions(..)}
import tools.lint_core.{
  Category(..),
  FileFacts(..),
  Finding(..),
  Fixability(..),
  Need(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  factScopes,
  mkRule,
  noFix,
}
import tools.lint_scope.{Binder(..), BinderKind(..), unusedBinders}
import tools.lint_shared.{ruleNameUnusedLocal}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameUnusedLocal,
      summary = "a `let` or `<-` binder that nothing reads",
      doc =
        "A name bound with `let` or `<-` that nothing uses afterwards. Either the line can go, or some later line was meant to use the name and uses another. There is no automatic fix, because the right-hand side may print or write something. To run it for that effect alone, write it on a line of its own, or as `_ <- step` in a `do` block. To keep the name, put an underscore in front of it.\n\nBefore:\n  average : List Int -> Int\n  average xs =\n    let total = sum xs\n    let size = length xs\n    sum xs / size\n\n  main = println (average [1, 2, 3])\nAfter:\n  average : List Int -> Int\n  average xs =\n    let total = sum xs\n    let size = length xs\n    total / size\n\n  main = println (average [1, 2, 3])",
      category = Style,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [NeedsScopes],
    }
    ruleUnusedLocal
    None

ruleUnusedLocal : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleUnusedLocal _ _ facts _ _ =
  map
    localFinding
    (filter
      (b => b.binderKind == BLet || b.binderKind == BDoBind)
      (unusedBinders (factScopes facts)))

localFinding : Binder -> Finding
localFinding b = Finding {
  rule = ruleNameUnusedLocal,
  message =
    "'\{b.binderName}' is bound but never read. Either the bound expression is dead work and the binding can be deleted, or a use of '\{b.binderName}' is missing; name it '_\{b.binderName}' to keep it on purpose, or when only the effect is wanted drop the binder (a bare statement; `let _ =` or `_ <-` in `do` code)",
  severity = SevWarning,
  loc = Some b.binderSpan,
  fix = noFix,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factScopes" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "unusedBinders" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameUnusedLocal" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameUnusedLocal")) (fa "summary" (ELit (LString "a `let` or `<-` binder that nothing reads"))) (fa "doc" (ELit (LString "A name bound with `let` or `<-` that nothing uses afterwards. Either the line can go, or some later line was meant to use the name and uses another. There is no automatic fix, because the right-hand side may print or write something. To run it for that effect alone, write it on a line of its own, or as `_ <- step` in a `do` block. To keep the name, put an underscore in front of it.\n\nBefore:\n  average : List Int -> Int\n  average xs =\n    let total = sum xs\n    let size = length xs\n    sum xs / size\n\n  main = println (average [1, 2, 3])\nAfter:\n  average : List Int -> Int\n  average xs =\n    let total = sum xs\n    let size = length xs\n    total / size\n\n  main = println (average [1, 2, 3])"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleUnusedLocal")) (EVar "None")))
(DTypeSig false "ruleUnusedLocal" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleUnusedLocal" (PWild PWild (PVar "facts") PWild PWild) (EApp (EApp (EVar "map") (EVar "localFinding")) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BLet")) (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BDoBind"))))) (EApp (EVar "unusedBinders") (EApp (EVar "factScopes") (EVar "facts"))))))
(DTypeSig false "localFinding" (TyFun (TyCon "Binder") (TyCon "Finding")))
(DFunDef false "localFinding" ((PVar "b")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameUnusedLocal")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' is bound but never read. Either the bound expression is dead work and the binding can be deleted, or a use of '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' is missing; name it '_"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' to keep it on purpose, or when only the effect is wanted drop the binder (a bare statement; `let _ =` or `_ <-` in `do` code)")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EFieldAccess (EVar "b") "binderSpan"))) (fa "fix" (EVar "noFix")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factScopes" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "unusedBinders" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameUnusedLocal" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameUnusedLocal")) (fa "summary" (ELit (LString "a `let` or `<-` binder that nothing reads"))) (fa "doc" (ELit (LString "A name bound with `let` or `<-` that nothing uses afterwards. Either the line can go, or some later line was meant to use the name and uses another. There is no automatic fix, because the right-hand side may print or write something. To run it for that effect alone, write it on a line of its own, or as `_ <- step` in a `do` block. To keep the name, put an underscore in front of it.\n\nBefore:\n  average : List Int -> Int\n  average xs =\n    let total = sum xs\n    let size = length xs\n    sum xs / size\n\n  main = println (average [1, 2, 3])\nAfter:\n  average : List Int -> Int\n  average xs =\n    let total = sum xs\n    let size = length xs\n    total / size\n\n  main = println (average [1, 2, 3])"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleUnusedLocal")) (EVar "None")))
(DTypeSig false "ruleUnusedLocal" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleUnusedLocal" (PWild PWild (PVar "facts") PWild PWild) (EApp (EApp (EMethodRef "map") (EVar "localFinding")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BLet")) (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BDoBind"))))) (EApp (EVar "unusedBinders") (EApp (EVar "factScopes") (EVar "facts"))))))
(DTypeSig false "localFinding" (TyFun (TyCon "Binder") (TyCon "Finding")))
(DFunDef false "localFinding" ((PVar "b")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameUnusedLocal")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' is bound but never read. Either the bound expression is dead work and the binding can be deleted, or a use of '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' is missing; name it '_"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' to keep it on purpose, or when only the effect is wanted drop the binder (a bare statement; `let _ =` or `_ <-` in `do` code)")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EFieldAccess (EVar "b") "binderSpan"))) (fa "fix" (EVar "noFix")))))
