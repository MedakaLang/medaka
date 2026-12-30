# META
source_lines=64
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-duplicate-body: a top-level function body structurally identical to one in another file (cross-file copy-paste).

import frontend.ast.{Decl(..)}
import frontend.parser.{Positions(..)}
import tools.lint_index.{ProjectIndex}
import driver.diagnostics.{Severity(..)}
import tools.lint_core.{
  Category(..),
  Finding(..),
  Fixability(..),
  Ratchet(..),
  RuleMeta(..),
  Scope(..),
  FileFacts,
  ProjectRule,
  Summary(..),
  factDupClauses,
  mkProjectRule,
}
import tools.lint_shared.{ruleNameDuplicateBody}
import tools.lint_dup.{DupOcc(..), dupJoin, dupOccsOfClauses}

export
rule : ProjectRule
rule =
  mkProjectRule
    RuleMeta {
      name = ruleNameDuplicateBody,
      summary =
        "top-level function body is structurally identical to one in another file (copy-paste; consolidate)",
      doc =
        "A top-level function whose body is structurally identical to one in another file (location-stripped, above a complexity floor) is copy-paste across modules. Consolidate into one module and import it. The same-file arm of the rule covers duplicates inside one file.\n\nBefore:\n  a.mdk: f x = big x\n  b.mdk: g y = big y   -- same body shape\nAfter:\n  one definition, imported where needed",
      category = Complexity,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    summarizeDuplicateBody
    evaluateDuplicateBody

-- The file's body-key occurrences, which is all the join needs of it.
summarizeDuplicateBody : String ->
  FileFacts ->
  Positions ->
  List Decl ->
  Summary
summarizeDuplicateBody path facts _ _ =
  DupOccs (map dropPath (dupOccsOfClauses path (factDupClauses facts)))

dropPath : DupOcc -> (Int, String, String)
dropPath occ = (occ.occLine, occ.occName, occ.occKey)

evaluateDuplicateBody : ProjectIndex -> List (String, Summary) -> List Finding
evaluateDuplicateBody _ files = dupJoin (flatMap occsOfFile files)

occsOfFile : (String, Summary) -> List DupOcc
occsOfFile (path, DupOccs occs) = map (withPath path) occs
occsOfFile (_, TwinFuns _ _) = []

withPath : String -> (Int, String, String) -> DupOcc
withPath path (line, name, key) =
  DupOcc { occFile = path, occLine = line, occName = name, occKey = key }
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "ProjectIndex" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "RuleMeta" true) (mem "Scope" true) (mem "FileFacts" false) (mem "ProjectRule" false) (mem "Summary" true) (mem "factDupClauses" false) (mem "mkProjectRule" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameDuplicateBody" false))))
(DUse false (UseGroup ("tools" "lint_dup") ((mem "DupOcc" true) (mem "dupJoin" false) (mem "dupOccsOfClauses" false))))
(DTypeSig true "rule" (TyCon "ProjectRule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkProjectRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDuplicateBody")) (fa "summary" (ELit (LString "top-level function body is structurally identical to one in another file (copy-paste; consolidate)"))) (fa "doc" (ELit (LString "A top-level function whose body is structurally identical to one in another file (location-stripped, above a complexity floor) is copy-paste across modules. Consolidate into one module and import it. The same-file arm of the rule covers duplicates inside one file.\n\nBefore:\n  a.mdk: f x = big x\n  b.mdk: g y = big y   -- same body shape\nAfter:\n  one definition, imported where needed"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "summarizeDuplicateBody")) (EVar "evaluateDuplicateBody")))
(DTypeSig false "summarizeDuplicateBody" (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Summary"))))))
(DFunDef false "summarizeDuplicateBody" ((PVar "path") (PVar "facts") PWild PWild) (EApp (EVar "DupOccs") (EApp (EApp (EVar "map") (EVar "dropPath")) (EApp (EApp (EVar "dupOccsOfClauses") (EVar "path")) (EApp (EVar "factDupClauses") (EVar "facts"))))))
(DTypeSig false "dropPath" (TyFun (TyCon "DupOcc") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))
(DFunDef false "dropPath" ((PVar "occ")) (ETuple (EFieldAccess (EVar "occ") "occLine") (EFieldAccess (EVar "occ") "occName") (EFieldAccess (EVar "occ") "occKey")))
(DTypeSig false "evaluateDuplicateBody" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "evaluateDuplicateBody" (PWild (PVar "files")) (EApp (EVar "dupJoin") (EApp (EApp (EVar "flatMap") (EVar "occsOfFile")) (EVar "files"))))
(DTypeSig false "occsOfFile" (TyFun (TyTuple (TyCon "String") (TyCon "Summary")) (TyApp (TyCon "List") (TyCon "DupOcc"))))
(DFunDef false "occsOfFile" ((PTuple (PVar "path") (PCon "DupOccs" (PVar "occs")))) (EApp (EApp (EVar "map") (EApp (EVar "withPath") (EVar "path"))) (EVar "occs")))
(DFunDef false "occsOfFile" ((PTuple PWild (PCon "TwinFuns" PWild PWild))) (EListLit))
(DTypeSig false "withPath" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")) (TyCon "DupOcc"))))
(DFunDef false "withPath" ((PVar "path") (PTuple (PVar "line") (PVar "name") (PVar "key"))) (ERecordCreate "DupOcc" ((fa "occFile" (EVar "path")) (fa "occLine" (EVar "line")) (fa "occName" (EVar "name")) (fa "occKey" (EVar "key")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "ProjectIndex" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "RuleMeta" true) (mem "Scope" true) (mem "FileFacts" false) (mem "ProjectRule" false) (mem "Summary" true) (mem "factDupClauses" false) (mem "mkProjectRule" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameDuplicateBody" false))))
(DUse false (UseGroup ("tools" "lint_dup") ((mem "DupOcc" true) (mem "dupJoin" false) (mem "dupOccsOfClauses" false))))
(DTypeSig true "rule" (TyCon "ProjectRule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkProjectRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameDuplicateBody")) (fa "summary" (ELit (LString "top-level function body is structurally identical to one in another file (copy-paste; consolidate)"))) (fa "doc" (ELit (LString "A top-level function whose body is structurally identical to one in another file (location-stripped, above a complexity floor) is copy-paste across modules. Consolidate into one module and import it. The same-file arm of the rule covers duplicates inside one file.\n\nBefore:\n  a.mdk: f x = big x\n  b.mdk: g y = big y   -- same body shape\nAfter:\n  one definition, imported where needed"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "summarizeDuplicateBody")) (EVar "evaluateDuplicateBody")))
(DTypeSig false "summarizeDuplicateBody" (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Summary"))))))
(DFunDef false "summarizeDuplicateBody" ((PVar "path") (PVar "facts") PWild PWild) (EApp (EVar "DupOccs") (EApp (EApp (EMethodRef "map") (EVar "dropPath")) (EApp (EApp (EVar "dupOccsOfClauses") (EVar "path")) (EApp (EVar "factDupClauses") (EVar "facts"))))))
(DTypeSig false "dropPath" (TyFun (TyCon "DupOcc") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))
(DFunDef false "dropPath" ((PVar "occ")) (ETuple (EFieldAccess (EVar "occ") "occLine") (EFieldAccess (EVar "occ") "occName") (EFieldAccess (EVar "occ") "occKey")))
(DTypeSig false "evaluateDuplicateBody" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Summary"))) (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "evaluateDuplicateBody" (PWild (PVar "files")) (EApp (EVar "dupJoin") (EApp (EApp (EDictApp "flatMap") (EVar "occsOfFile")) (EVar "files"))))
(DTypeSig false "occsOfFile" (TyFun (TyTuple (TyCon "String") (TyCon "Summary")) (TyApp (TyCon "List") (TyCon "DupOcc"))))
(DFunDef false "occsOfFile" ((PTuple (PVar "path") (PCon "DupOccs" (PVar "occs")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "withPath") (EVar "path"))) (EVar "occs")))
(DFunDef false "occsOfFile" ((PTuple PWild (PCon "TwinFuns" PWild PWild))) (EListLit))
(DTypeSig false "withPath" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")) (TyCon "DupOcc"))))
(DFunDef false "withPath" ((PVar "path") (PTuple (PVar "line") (PVar "name") (PVar "key"))) (ERecordCreate "DupOcc" ((fa "occFile" (EVar "path")) (fa "occLine" (EVar "line")) (fa "occName" (EVar "name")) (fa "occKey" (EVar "key")))))
