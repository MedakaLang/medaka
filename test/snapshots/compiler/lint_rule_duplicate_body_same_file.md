# META
source_lines=96
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-duplicate-body (same-file arm): two top-level functions in one file with structurally identical bodies.

import frontend.ast.{Loc(..), Expr(..), Decl(..)}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import support.util.{listLen, filterList, joinWith}
import list.{sortOn}
import tools.lint_core.{
  Category(..),
  DupClause(..),
  FileFacts(..),
  Finding(..),
  Fixability(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex(..),
  mkRule,
  factDupClauses,
  noFix,
}
import tools.lint_dup.{bucketsWhere}
import tools.lint_shared.{lineLoc, ruleNameDuplicateBody}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameDuplicateBody,
      summary =
        "top-level function body is structurally identical to another top-level function in the SAME file (copy-paste; consolidate) — the in-file counterpart of the cross-file rule of the same name",
      doc =
        "Two top-level functions with the same body, in one file or in two files of the project. A correction to one of them is easily forgotten in the other. Keep one and call it from both places. Very short bodies are not compared.\n\nBefore:\n  ticketSize : Int -> String\n  ticketSize n =\n    if n > 640 then\n      \"wide\"\n    else if n > 320 then\n      \"narrow\"\n    else if n > 80 then\n      \"tiny\"\n    else\n      \"hidden\"\n\n  posterSize : Int -> String\n  posterSize n =\n    if n > 640 then\n      \"wide\"\n    else if n > 320 then\n      \"narrow\"\n    else if n > 80 then\n      \"tiny\"\n    else\n      \"hidden\"\n\n  main = println (ticketSize 400 ++ posterSize 90)\nAfter:\n  sizeName : Int -> String\n  sizeName n =\n    if n > 640 then\n      \"wide\"\n    else if n > 320 then\n      \"narrow\"\n    else if n > 80 then\n      \"tiny\"\n    else\n      \"hidden\"\n\n  main = println (sizeName 400 ++ sizeName 90)",
      category = Complexity,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleDuplicateBodySameFile
    None

-- Same-file eligibility uses a HIGHER complexity floor than the cross-file
-- rule.  This is not tuning-to-the-corpus: it is a structural consequence of
-- how the two comparisons scale.  Cross-file compares bodies across a small
-- number of DISTINCT files, so a coincidental small-body match is rare — the
-- collision space is O(files).  Same-file compares every top-level body in ONE
-- file against every OTHER body in that same file, so the collision space is
-- O(bindings²) — and a file the size of `typecheck.mdk` has thousands of small
-- one-line helpers (`ppTyAtom (TyFun a b) = "(" ++ ppTy (TyFun a b) ++ ")"`-
-- shaped wrappers, single-arm forwarding accessors) whose bodies coincide by
-- sheer combinatorics, not because anyone copied anything.
dupSameFileComplexityThreshold : Int
dupSameFileComplexityThreshold = 20

-- The counterpart within one file of the cross-file duplicate-body rule, which
-- groups the bodies of two or more files.  It compares by the same key
-- (`lint_dup.clauseKey`), under a higher floor, and is registered under the same
-- name, so one name in `--disable`, `--only` or a directive covers both.
--
-- It compares one clause at a time.  A function whose clauses all match another's is
-- reported once for each clause, and one whose clauses are all small is not
-- reported: within a file every body meets every other, so joining the clauses
-- would need a floor of its own.
isComparedInFile : DupClause -> Bool
isComparedInFile c = c.dcCost >= dupSameFileComplexityThreshold && not c.dcPure

ruleDuplicateBodySameFile : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleDuplicateBodySameFile _ _ facts _ _ =
  factDupClauses facts
    |> filterList isComparedInFile
    |> bucketsWhere (c => c.dcKey) (same => listLen same >= 2)
    |> flatMap sameFileFindings

sameFileFindings : List DupClause -> List Finding
sameFileFindings same = map (sameFileFinding same) (sortOn (c => c.dcLine) same)

sameFileFinding : List DupClause -> DupClause -> Finding
sameFileFinding same c =
  let others = filterList (/= c.dcName) (map (other => other.dcName) same)
  Finding {
    rule = ruleNameDuplicateBody,
    message =
      "function '\{c.dcName}' has a body structurally identical to '\{joinWith "', '" others}' in this same file — consolidate into one function",
    severity = SevWarning,
    loc = Some (lineLoc "" c.dcLine),
    fix = noFix,
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "filterList" false) (mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "DupClause" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" true) (mem "mkRule" false) (mem "factDupClauses" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_dup") ((mem "bucketsWhere" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "lineLoc" false) (mem "ruleNameDuplicateBody" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDuplicateBody")) (fa "summary" (ELit (LString "top-level function body is structurally identical to another top-level function in the SAME file (copy-paste; consolidate) — the in-file counterpart of the cross-file rule of the same name"))) (fa "doc" (ELit (LString "Two top-level functions with the same body, in one file or in two files of the project. A correction to one of them is easily forgotten in the other. Keep one and call it from both places. Very short bodies are not compared.\n\nBefore:\n  ticketSize : Int -> String\n  ticketSize n =\n    if n > 640 then\n      \"wide\"\n    else if n > 320 then\n      \"narrow\"\n    else if n > 80 then\n      \"tiny\"\n    else\n      \"hidden\"\n\n  posterSize : Int -> String\n  posterSize n =\n    if n > 640 then\n      \"wide\"\n    else if n > 320 then\n      \"narrow\"\n    else if n > 80 then\n      \"tiny\"\n    else\n      \"hidden\"\n\n  main = println (ticketSize 400 ++ posterSize 90)\nAfter:\n  sizeName : Int -> String\n  sizeName n =\n    if n > 640 then\n      \"wide\"\n    else if n > 320 then\n      \"narrow\"\n    else if n > 80 then\n      \"tiny\"\n    else\n      \"hidden\"\n\n  main = println (sizeName 400 ++ sizeName 90)"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleDuplicateBodySameFile")) (EVar "None")))
(DTypeSig false "dupSameFileComplexityThreshold" (TyCon "Int"))
(DFunDef false "dupSameFileComplexityThreshold" () (ELit (LInt 20)))
(DTypeSig false "isComparedInFile" (TyFun (TyCon "DupClause") (TyCon "Bool")))
(DFunDef false "isComparedInFile" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "c") "dcCost") (EVar "dupSameFileComplexityThreshold")) (EApp (EVar "not") (EFieldAccess (EVar "c") "dcPure"))))
(DTypeSig false "ruleDuplicateBodySameFile" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleDuplicateBodySameFile" (PWild PWild (PVar "facts") PWild PWild) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "factDupClauses") (EVar "facts")) (EApp (EVar "filterList") (EVar "isComparedInFile"))) (EApp (EApp (EVar "bucketsWhere") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "dcKey"))) (ELam ((PVar "same")) (EBinOp ">=" (EApp (EVar "listLen") (EVar "same")) (ELit (LInt 2)))))) (EApp (EVar "flatMap") (EVar "sameFileFindings"))))
(DTypeSig false "sameFileFindings" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "sameFileFindings" ((PVar "same")) (EApp (EApp (EVar "map") (EApp (EVar "sameFileFinding") (EVar "same"))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "dcLine"))) (EVar "same"))))
(DTypeSig false "sameFileFinding" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyFun (TyCon "DupClause") (TyCon "Finding"))))
(DFunDef false "sameFileFinding" ((PVar "same") (PVar "c")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EFieldAccess (EVar "c") "dcName")))) (EApp (EApp (EVar "map") (ELam ((PVar "other")) (EFieldAccess (EVar "other") "dcName"))) (EVar "same")))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDuplicateBody")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "function '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "dcName"))) (ELit (LString "' has a body structurally identical to '"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "', '"))) (EVar "others")))) (ELit (LString "' in this same file — consolidate into one function")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EVar "lineLoc") (ELit (LString ""))) (EFieldAccess (EVar "c") "dcLine")))) (fa "fix" (EVar "noFix")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "filterList" false) (mem "joinWith" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "DupClause" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" true) (mem "mkRule" false) (mem "factDupClauses" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_dup") ((mem "bucketsWhere" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "lineLoc" false) (mem "ruleNameDuplicateBody" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDuplicateBody")) (fa "summary" (ELit (LString "top-level function body is structurally identical to another top-level function in the SAME file (copy-paste; consolidate) — the in-file counterpart of the cross-file rule of the same name"))) (fa "doc" (ELit (LString "Two top-level functions with the same body, in one file or in two files of the project. A correction to one of them is easily forgotten in the other. Keep one and call it from both places. Very short bodies are not compared.\n\nBefore:\n  ticketSize : Int -> String\n  ticketSize n =\n    if n > 640 then\n      \"wide\"\n    else if n > 320 then\n      \"narrow\"\n    else if n > 80 then\n      \"tiny\"\n    else\n      \"hidden\"\n\n  posterSize : Int -> String\n  posterSize n =\n    if n > 640 then\n      \"wide\"\n    else if n > 320 then\n      \"narrow\"\n    else if n > 80 then\n      \"tiny\"\n    else\n      \"hidden\"\n\n  main = println (ticketSize 400 ++ posterSize 90)\nAfter:\n  sizeName : Int -> String\n  sizeName n =\n    if n > 640 then\n      \"wide\"\n    else if n > 320 then\n      \"narrow\"\n    else if n > 80 then\n      \"tiny\"\n    else\n      \"hidden\"\n\n  main = println (sizeName 400 ++ sizeName 90)"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleDuplicateBodySameFile")) (EVar "None")))
(DTypeSig false "dupSameFileComplexityThreshold" (TyCon "Int"))
(DFunDef false "dupSameFileComplexityThreshold" () (ELit (LInt 20)))
(DTypeSig false "isComparedInFile" (TyFun (TyCon "DupClause") (TyCon "Bool")))
(DFunDef false "isComparedInFile" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "c") "dcCost") (EVar "dupSameFileComplexityThreshold")) (EApp (EVar "not") (EFieldAccess (EVar "c") "dcPure"))))
(DTypeSig false "ruleDuplicateBodySameFile" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleDuplicateBodySameFile" (PWild PWild (PVar "facts") PWild PWild) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "factDupClauses") (EVar "facts")) (EApp (EVar "filterList") (EVar "isComparedInFile"))) (EApp (EApp (EVar "bucketsWhere") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "dcKey"))) (ELam ((PVar "same")) (EBinOp ">=" (EApp (EVar "listLen") (EVar "same")) (ELit (LInt 2)))))) (EApp (EDictApp "flatMap") (EVar "sameFileFindings"))))
(DTypeSig false "sameFileFindings" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "sameFileFindings" ((PVar "same")) (EApp (EApp (EMethodRef "map") (EApp (EVar "sameFileFinding") (EVar "same"))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "dcLine"))) (EVar "same"))))
(DTypeSig false "sameFileFinding" (TyFun (TyApp (TyCon "List") (TyCon "DupClause")) (TyFun (TyCon "DupClause") (TyCon "Finding"))))
(DFunDef false "sameFileFinding" ((PVar "same") (PVar "c")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EFieldAccess (EVar "c") "dcName")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "other")) (EFieldAccess (EVar "other") "dcName"))) (EVar "same")))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameDuplicateBody")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "function '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "dcName"))) (ELit (LString "' has a body structurally identical to '"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "', '"))) (EVar "others")))) (ELit (LString "' in this same file — consolidate into one function")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EVar "lineLoc") (ELit (LString ""))) (EFieldAccess (EVar "c") "dcLine")))) (fa "fix" (EVar "noFix")))))))
