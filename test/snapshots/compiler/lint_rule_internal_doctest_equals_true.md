# META
source_lines=88
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-doctest-equals-true: a doctest example `> e == x` whose expected output is `True`. Write `> e` with `x` as the expected output.

import frontend.ast.{Loc(..)}
import driver.diagnostics.{Severity(..)}
import frontend.lexer.{Comment, commentLine, commentText}
import support.util.splitNl
import string.{contains, startsWith, stripPrefix, stripSuffix, trim}
import tools.lint_core.{
  Category(..),
  FileFacts,
  Finding(..),
  Fixability(..),
  ProseComments(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  factProseComments,
  mkRule,
  noFix,
}
import tools.lint_shared.{ruleNameDoctestEqualsTrue}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameDoctestEqualsTrue,
      summary =
        "doctest example `> e == x` expects `True`; state `x` as the expected output instead",
      doc =
        "A doctest `> e == x` with expected output `True` proves less and reads worse than `> e` with expected output `x`: a failure prints only `False`, never the value. Run the example to read off the value's rendering before rewriting it, or move the check to the `*_test.mdk` sibling when the value does not show.\n\nBefore:\n  -- > reverse [1, 2] == [2, 1]\n  -- True\nAfter:\n  -- > reverse [1, 2]\n  -- [2, 1]",
      category = Style,
      scope = Internal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    (_ _ facts _ _ => doctestFindings facts)
    None

doctestFindings : FileFacts -> List Finding
doctestFindings facts =
  let prose = factProseComments facts
  lineRuns
      (map (c => (commentLine c, lineBody (commentText c))) prose.proseLines)
    ++ flatMap blockRun prose.proseBlocks

-- Consecutive `--` comment lines pair a line with its successor.
lineRuns : List (Int, String) -> List Finding
lineRuns ((n, a) :: (m, b) :: rest) = hitAt n m a b ++ lineRuns ((m, b) :: rest)
lineRuns _ = []

blockRun : Comment -> List Finding
blockRun c = go (commentLine c) (map blockBody (splitNl (commentText c)))
  where
    go n (a :: b :: rest) = hitAt n (n + 1) a b ++ go (n + 1) (b :: rest)
    go _ _ = []

-- `m` is the line after `n`; two `--` lines that are not adjacent never pair.
hitAt : Int -> Int -> String -> String -> List Finding
hitAt n m a b =
  if m == n + 1 && b == "True" && isEqualsExample a then [finding n] else []

lineBody : String -> String
lineBody s = trim (optionOr s (stripPrefix "--" s))

-- A block line without its `{-` / `-}` delimiters.
blockBody : String -> String
blockBody s = trim (dropClose (dropOpen (trim s)))
  where
    dropOpen t = optionOr t (stripPrefix "{-" t)
    dropClose t = optionOr t (stripSuffix "-}" t)

isEqualsExample : String -> Bool
isEqualsExample l = contains " == " l && startsWith "> " l

finding : Int -> Finding
finding line = Finding {
  rule = ruleNameDoctestEqualsTrue,
  message =
    "doctest `> e == x` expecting `True`: write `> e` and give `x` as the expected output",
  severity = SevWarning,
  loc = Some (Loc "" line 1 line 1),
  fix = noFix,
}
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseName ("support" "util" "splitNl")))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "ProseComments" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "factProseComments" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameDoctestEqualsTrue" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDoctestEqualsTrue")) (fa "summary" (ELit (LString "doctest example `> e == x` expects `True`; state `x` as the expected output instead"))) (fa "doc" (ELit (LString "A doctest `> e == x` with expected output `True` proves less and reads worse than `> e` with expected output `x`: a failure prints only `False`, never the value. Run the example to read off the value's rendering before rewriting it, or move the check to the `*_test.mdk` sibling when the value does not show.\n\nBefore:\n  -- > reverse [1, 2] == [2, 1]\n  -- True\nAfter:\n  -- > reverse [1, 2]\n  -- [2, 1]"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (ELam (PWild PWild (PVar "facts") PWild PWild) (EApp (EVar "doctestFindings") (EVar "facts")))) (EVar "None")))
(DTypeSig false "doctestFindings" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "doctestFindings" ((PVar "facts")) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "factProseComments") (EVar "facts"))) (DoExpr (EBinOp "++" (EApp (EVar "lineRuns") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "lineBody") (EApp (EVar "commentText") (EVar "c")))))) (EFieldAccess (EVar "prose") "proseLines"))) (EApp (EApp (EVar "flatMap") (EVar "blockRun")) (EFieldAccess (EVar "prose") "proseBlocks"))))))
(DTypeSig false "lineRuns" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "lineRuns" ((PCons (PTuple (PVar "n") (PVar "a")) (PCons (PTuple (PVar "m") (PVar "b")) (PVar "rest")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "hitAt") (EVar "n")) (EVar "m")) (EVar "a")) (EVar "b")) (EApp (EVar "lineRuns") (EBinOp "::" (ETuple (EVar "m") (EVar "b")) (EVar "rest")))))
(DFunDef false "lineRuns" (PWild) (EListLit))
(DTypeSig false "blockRun" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "blockRun" ((PVar "c")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "hitAt") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "a")) (EVar "b")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "b") (EVar "rest"))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EApp (EVar "commentLine") (EVar "c"))) (EApp (EApp (EVar "map") (EVar "blockBody")) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c")))))))
(DTypeSig false "hitAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "hitAt" ((PVar "n") (PVar "m") (PVar "a") (PVar "b")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "m") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EBinOp "==" (EVar "b") (ELit (LString "True")))) (EApp (EVar "isEqualsExample") (EVar "a"))) (EListLit (EApp (EVar "finding") (EVar "n"))) (EListLit)))
(DTypeSig false "lineBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lineBody" ((PVar "s")) (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "--"))) (EVar "s")))))
(DTypeSig false "blockBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blockBody" ((PVar "s")) (ELetGroup ((lgb "dropOpen" (clause ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t"))))) (lgb "dropClose" (clause ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "-}"))) (EVar "t")))))) (EApp (EVar "trim") (EApp (EVar "dropClose") (EApp (EVar "dropOpen") (EApp (EVar "trim") (EVar "s")))))))
(DTypeSig false "isEqualsExample" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isEqualsExample" ((PVar "l")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString " == "))) (EVar "l")) (EApp (EApp (EVar "startsWith") (ELit (LString "> "))) (EVar "l"))))
(DTypeSig false "finding" (TyFun (TyCon "Int") (TyCon "Finding")))
(DFunDef false "finding" ((PVar "line")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDoctestEqualsTrue")) (fa "message" (ELit (LString "doctest `> e == x` expecting `True`: write `> e` and give `x` as the expected output"))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 1))) (EVar "line")) (ELit (LInt 1))))) (fa "fix" (EVar "noFix")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseName ("support" "util" "splitNl")))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "ProseComments" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "factProseComments" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameDoctestEqualsTrue" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDoctestEqualsTrue")) (fa "summary" (ELit (LString "doctest example `> e == x` expects `True`; state `x` as the expected output instead"))) (fa "doc" (ELit (LString "A doctest `> e == x` with expected output `True` proves less and reads worse than `> e` with expected output `x`: a failure prints only `False`, never the value. Run the example to read off the value's rendering before rewriting it, or move the check to the `*_test.mdk` sibling when the value does not show.\n\nBefore:\n  -- > reverse [1, 2] == [2, 1]\n  -- True\nAfter:\n  -- > reverse [1, 2]\n  -- [2, 1]"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (ELam (PWild PWild (PVar "facts") PWild PWild) (EApp (EVar "doctestFindings") (EVar "facts")))) (EVar "None")))
(DTypeSig false "doctestFindings" (TyFun (TyCon "FileFacts") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "doctestFindings" ((PVar "facts")) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "factProseComments") (EVar "facts"))) (DoExpr (EBinOp "++" (EApp (EVar "lineRuns") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EApp (EVar "commentLine") (EVar "c")) (EApp (EVar "lineBody") (EApp (EVar "commentText") (EVar "c")))))) (EFieldAccess (EVar "prose") "proseLines"))) (EApp (EApp (EDictApp "flatMap") (EVar "blockRun")) (EFieldAccess (EVar "prose") "proseBlocks"))))))
(DTypeSig false "lineRuns" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "lineRuns" ((PCons (PTuple (PVar "n") (PVar "a")) (PCons (PTuple (PVar "m") (PVar "b")) (PVar "rest")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "hitAt") (EVar "n")) (EVar "m")) (EVar "a")) (EVar "b")) (EApp (EVar "lineRuns") (EBinOp "::" (ETuple (EVar "m") (EVar "b")) (EVar "rest")))))
(DFunDef false "lineRuns" (PWild) (EListLit))
(DTypeSig false "blockRun" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "blockRun" ((PVar "c")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "hitAt") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "a")) (EVar "b")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EBinOp "::" (EVar "b") (EVar "rest"))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "go") (EApp (EVar "commentLine") (EVar "c"))) (EApp (EApp (EMethodRef "map") (EVar "blockBody")) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c")))))))
(DTypeSig false "hitAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "hitAt" ((PVar "n") (PVar "m") (PVar "a") (PVar "b")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "m") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EBinOp "==" (EVar "b") (ELit (LString "True")))) (EApp (EVar "isEqualsExample") (EVar "a"))) (EListLit (EApp (EVar "finding") (EVar "n"))) (EListLit)))
(DTypeSig false "lineBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lineBody" ((PVar "s")) (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "--"))) (EVar "s")))))
(DTypeSig false "blockBody" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blockBody" ((PVar "s")) (ELetGroup ((lgb "dropOpen" (clause ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t"))))) (lgb "dropClose" (clause ((PVar "t")) (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "-}"))) (EVar "t")))))) (EApp (EVar "trim") (EApp (EVar "dropClose") (EApp (EVar "dropOpen") (EApp (EVar "trim") (EVar "s")))))))
(DTypeSig false "isEqualsExample" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isEqualsExample" ((PVar "l")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString " == "))) (EVar "l")) (EApp (EApp (EVar "startsWith") (ELit (LString "> "))) (EVar "l"))))
(DTypeSig false "finding" (TyFun (TyCon "Int") (TyCon "Finding")))
(DFunDef false "finding" ((PVar "line")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDoctestEqualsTrue")) (fa "message" (ELit (LString "doctest `> e == x` expecting `True`: write `> e` and give `x` as the expected output"))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 1))) (EVar "line")) (ELit (LInt 1))))) (fa "fix" (EVar "noFix")))))
