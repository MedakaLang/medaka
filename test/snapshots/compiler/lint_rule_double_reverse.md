# META
source_lines=72
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-double-reverse: `reverse (reverse x)` is `x`. Drop the double reversal.

import driver.diagnostics.{Severity(..)}
import tools.lint_core.{
  Applicability(..),
  Category(..),
  Fixability(..),
  Memo,
  Need(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  mkVisitorRule,
  memoGet,
  memoNew,
}
import tools.lint_hints.{
  Hint,
  HintCond(..),
  HintRow(..),
  compileHints,
  hintVisitors,
}
import tools.lint_shared.{ruleNameDoubleReverse}

export
rule : Rule
rule =
  mkVisitorRule
    RuleMeta {
      name = ruleNameDoubleReverse,
      summary = "`reverse (reverse x)` is `x`. Drop the double reversal",
      doc =
        "Reversing a list twice returns the original list after two traversals. `reverse` is the one of `list`. The fix drops what made the value a list, so it is unsafe unless the enclosing declaration has a signature or the value says its own type.\n\nBefore:\n  reverse (reverse xs)\nAfter:\n  xs",
      category = Complexity,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = Fixable,
      needs = [NeedsScopes, NeedsStdlibIndex, NeedsWildIndex],
    }
    (idx path facts pos decls =>
      hintVisitors
        ruleNameDoubleReverse
        SevWarning
        (memoGet reverseHints)
        idx
        path
        facts
        pos
        decls)
    None

-- ── rule: double-reverse ──────────────────────────────────────────────────────
-- `reverse (reverse x)` → `x` (`reverse` is an involution).  Both `reverse`
-- heads must be `list`'s: another `reverse` need not be an involution, and its fix is
-- withheld.
export
hintRows : List HintRow
hintRows = [
  HintRow {
    rowText = "reverse (reverse a) ==> a",
    rowMessage = "`reverse (reverse …)` is a no-op",
    rowFix = "drop the double reversal",
    rowApplicability = Safe,
    rowConds = [HeadFrom "list" "reverse", Unpins "a"],
  },
]

reverseHints : Memo (List Hint)
reverseHints = memoNew (_ => compileHints hintRows)
# DESUGAR
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "mkVisitorRule" false) (mem "memoGet" false) (mem "memoNew" false))))
(DUse false (UseGroup ("tools" "lint_hints") ((mem "Hint" false) (mem "HintCond" true) (mem "HintRow" true) (mem "compileHints" false) (mem "hintVisitors" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameDoubleReverse" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDoubleReverse")) (fa "summary" (ELit (LString "`reverse (reverse x)` is `x`. Drop the double reversal"))) (fa "doc" (ELit (LString "Reversing a list twice returns the original list after two traversals. `reverse` is the one of `list`. The fix drops what made the value a list, so it is unsafe unless the enclosing declaration has a signature or the value says its own type.\n\nBefore:\n  reverse (reverse xs)\nAfter:\n  xs"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsStdlibIndex") (EVar "NeedsWildIndex")))))) (ELam ((PVar "idx") (PVar "path") (PVar "facts") (PVar "pos") (PVar "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hintVisitors") (EVar "ruleNameDoubleReverse")) (EVar "SevWarning")) (EApp (EVar "memoGet") (EVar "reverseHints"))) (EVar "idx")) (EVar "path")) (EVar "facts")) (EVar "pos")) (EVar "decls")))) (EVar "None")))
(DTypeSig true "hintRows" (TyApp (TyCon "List") (TyCon "HintRow")))
(DFunDef false "hintRows" () (EListLit (ERecordCreate "HintRow" ((fa "rowText" (ELit (LString "reverse (reverse a) ==> a"))) (fa "rowMessage" (ELit (LString "`reverse (reverse …)` is a no-op"))) (fa "rowFix" (ELit (LString "drop the double reversal"))) (fa "rowApplicability" (EVar "Safe")) (fa "rowConds" (EListLit (EApp (EApp (EVar "HeadFrom") (ELit (LString "list"))) (ELit (LString "reverse"))) (EApp (EVar "Unpins") (ELit (LString "a")))))))))
(DTypeSig false "reverseHints" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "Hint"))))
(DFunDef false "reverseHints" () (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "compileHints") (EVar "hintRows")))))
# MARK
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "mkVisitorRule" false) (mem "memoGet" false) (mem "memoNew" false))))
(DUse false (UseGroup ("tools" "lint_hints") ((mem "Hint" false) (mem "HintCond" true) (mem "HintRow" true) (mem "compileHints" false) (mem "hintVisitors" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameDoubleReverse" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDoubleReverse")) (fa "summary" (ELit (LString "`reverse (reverse x)` is `x`. Drop the double reversal"))) (fa "doc" (ELit (LString "Reversing a list twice returns the original list after two traversals. `reverse` is the one of `list`. The fix drops what made the value a list, so it is unsafe unless the enclosing declaration has a signature or the value says its own type.\n\nBefore:\n  reverse (reverse xs)\nAfter:\n  xs"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsStdlibIndex") (EVar "NeedsWildIndex")))))) (ELam ((PVar "idx") (PVar "path") (PVar "facts") (PVar "pos") (PVar "decls")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hintVisitors") (EVar "ruleNameDoubleReverse")) (EVar "SevWarning")) (EApp (EVar "memoGet") (EVar "reverseHints"))) (EVar "idx")) (EVar "path")) (EVar "facts")) (EVar "pos")) (EVar "decls")))) (EVar "None")))
(DTypeSig true "hintRows" (TyApp (TyCon "List") (TyCon "HintRow")))
(DFunDef false "hintRows" () (EListLit (ERecordCreate "HintRow" ((fa "rowText" (ELit (LString "reverse (reverse a) ==> a"))) (fa "rowMessage" (ELit (LString "`reverse (reverse …)` is a no-op"))) (fa "rowFix" (ELit (LString "drop the double reversal"))) (fa "rowApplicability" (EVar "Safe")) (fa "rowConds" (EListLit (EApp (EApp (EVar "HeadFrom") (ELit (LString "list"))) (ELit (LString "reverse"))) (EApp (EVar "Unpins") (ELit (LString "a")))))))))
(DTypeSig false "reverseHints" (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "Hint"))))
(DFunDef false "reverseHints" () (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "compileHints") (EVar "hintRows")))))
