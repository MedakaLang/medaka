# META
source_lines=83
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_lint.mdk — the style findings a check is asked for: those of some
-- files, as `medaka lint --json` makes them.

import driver.diag_json.{cjAllToJson}
import json.{Json}
import tools.lint.{
  Finding, LintedSource, mergeProjectIntoTriples, splitLintNames, indexForRun,
  StdlibIndex, PackageSplit(..), splitByPackages
}
import tools.lint_cmd.{
  faultEntry, lintFilesToDiagQuads, lintRunOf, projectJsonFindings,
  dropQuadParse
}
import tools.lsp_message.{fieldStr}
import tools.mcp_reply.{
  ReplyBody(..), ToolReply, succeeded, failed, toolArgError, cannotReadFile,
  firstUnreadable
}
import tools.mcp_schema.{pathsArg}

-- A comma-separated list of rule names, split as the flags of `medaka lint` are; empty
-- when it was not given.
lintNameListArg : String -> Json -> List String
lintNameListArg key args = match fieldStr key args
  None => []
  Some "" => []
  Some s => splitLintNames s

-- The findings of each of [paths], with its parse for the project rules.  [idx], the
-- index of the standard library, is built once for a request: it parses that library.
export
lintPathsToDiagQuads : StdlibIndex ->
  List String ->
  List String ->
  List String ->
  List String ->
  <IO> List LintedSource
lintPathsToDiagQuads idx disable only deny paths =
  lintFilesToDiagQuads (lintRunOf idx disable only deny) paths

-- The project rules' findings of a request, as `medaka lint --json` makes them.
export
projectMcpFindings : StdlibIndex ->
  List String ->
  List String ->
  List String ->
  List LintedSource ->
  <IO> List Finding
projectMcpFindings idx disable only deny =
  projectJsonFindings (lintRunOf idx disable only deny)

-- The answer to `lint`: the document `medaka lint --json` prints, project rules
-- included.  [paths] is what those rules run over, so each of their findings has its
-- file there.
export
runLintTool : Json -> <IO> ToolReply
runLintTool args = match pathsArg args
  None =>
    toolArgError
      "medaka_check: missing or invalid argument — require 'paths' (array of strings)"
  Some paths => match firstUnreadable paths
    Some (path, e) => cannotReadFile "medaka_check" path e
    None => lintReadable paths args

lintReadable : List String -> Json -> <IO> ToolReply
lintReadable paths args =
  let disable = lintNameListArg "disable" args
  let only = lintNameListArg "only" args
  let deny = lintNameListArg "deny" args
  -- at most once per REQUEST, not per path (see lintPathsToDiagQuads) — and
  -- not at all when no index reader is active for these paths (see
  -- `indexForRun`).
  let PackageSplit { lintable, refused } = splitByPackages paths
  let faulty = map (faultEntry << fst) refused
  match indexForRun False only disable lintable
    Err faults =>
      failed (DiagnosticFiles (cjAllToJson (faulty ++ map faultEntry faults)))
    Ok idx =>
      let quads = lintPathsToDiagQuads idx disable only deny lintable
      let perFile = map dropQuadParse quads
      let cross = projectMcpFindings idx disable only deny quads
      let found = cjAllToJson (faulty ++ mergeProjectIntoTriples cross perFile)
      (if isEmpty faulty then succeeded else failed) (DiagnosticFiles found)
# DESUGAR
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("json") ((mem "Json" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" false) (mem "LintedSource" false) (mem "mergeProjectIntoTriples" false) (mem "splitLintNames" false) (mem "indexForRun" false) (mem "StdlibIndex" false) (mem "PackageSplit" true) (mem "splitByPackages" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "faultEntry" false) (mem "lintFilesToDiagQuads" false) (mem "lintRunOf" false) (mem "projectJsonFindings" false) (mem "dropQuadParse" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" false) (mem "succeeded" false) (mem "failed" false) (mem "toolArgError" false) (mem "cannotReadFile" false) (mem "firstUnreadable" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "pathsArg" false))))
(DTypeSig false "lintNameListArg" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lintNameListArg" ((PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (EVar "key")) (EVar "args")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PLit (LString ""))) () (EListLit)) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "splitLintNames") (EVar "s")))))
(DTypeSig true "lintPathsToDiagQuads" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "LintedSource")))))))))
(DFunDef false "lintPathsToDiagQuads" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny") (PVar "paths")) (EApp (EApp (EVar "lintFilesToDiagQuads") (EApp (EApp (EApp (EApp (EVar "lintRunOf") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny"))) (EVar "paths")))
(DTypeSig true "projectMcpFindings" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LintedSource")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "projectMcpFindings" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny")) (EApp (EVar "projectJsonFindings") (EApp (EApp (EApp (EApp (EVar "lintRunOf") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny"))))
(DTypeSig true "runLintTool" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))
(DFunDef false "runLintTool" ((PVar "args")) (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: missing or invalid argument — require 'paths' (array of strings)")))) (arm (PCon "Some" (PVar "paths")) () (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "lintReadable") (EVar "paths")) (EVar "args")))))))
(DTypeSig false "lintReadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "lintReadable" ((PVar "paths") (PVar "args")) (EBlock (DoLet false false (PVar "disable") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "disable"))) (EVar "args"))) (DoLet false false (PVar "only") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "only"))) (EVar "args"))) (DoLet false false (PVar "deny") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "deny"))) (EVar "args"))) (DoLet false false (PRec "PackageSplit" ((rf "lintable" None) (rf "refused" None)) false) (EApp (EVar "splitByPackages") (EVar "paths"))) (DoLet false false (PVar "faulty") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "faultEntry") (EVar "fst"))) (EVar "refused"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "indexForRun") (EVar "False")) (EVar "only")) (EVar "disable")) (EVar "lintable")) (arm (PCon "Err" (PVar "faults")) () (EApp (EVar "failed") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EBinOp "++" (EVar "faulty") (EApp (EApp (EVar "map") (EVar "faultEntry")) (EVar "faults"))))))) (arm (PCon "Ok" (PVar "idx")) () (EBlock (DoLet false false (PVar "quads") (EApp (EApp (EApp (EApp (EApp (EVar "lintPathsToDiagQuads") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "lintable"))) (DoLet false false (PVar "perFile") (EApp (EApp (EVar "map") (EVar "dropQuadParse")) (EVar "quads"))) (DoLet false false (PVar "cross") (EApp (EApp (EApp (EApp (EApp (EVar "projectMcpFindings") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "quads"))) (DoLet false false (PVar "found") (EApp (EVar "cjAllToJson") (EBinOp "++" (EVar "faulty") (EApp (EApp (EVar "mergeProjectIntoTriples") (EVar "cross")) (EVar "perFile"))))) (DoExpr (EApp (EIf (EApp (EVar "isEmpty") (EVar "faulty")) (EVar "succeeded") (EVar "failed")) (EApp (EVar "DiagnosticFiles") (EVar "found"))))))))))
# MARK
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("json") ((mem "Json" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" false) (mem "LintedSource" false) (mem "mergeProjectIntoTriples" false) (mem "splitLintNames" false) (mem "indexForRun" false) (mem "StdlibIndex" false) (mem "PackageSplit" true) (mem "splitByPackages" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "faultEntry" false) (mem "lintFilesToDiagQuads" false) (mem "lintRunOf" false) (mem "projectJsonFindings" false) (mem "dropQuadParse" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" false) (mem "succeeded" false) (mem "failed" false) (mem "toolArgError" false) (mem "cannotReadFile" false) (mem "firstUnreadable" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "pathsArg" false))))
(DTypeSig false "lintNameListArg" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lintNameListArg" ((PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (EVar "key")) (EVar "args")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PLit (LString ""))) () (EListLit)) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "splitLintNames") (EVar "s")))))
(DTypeSig true "lintPathsToDiagQuads" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "LintedSource")))))))))
(DFunDef false "lintPathsToDiagQuads" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny") (PVar "paths")) (EApp (EApp (EVar "lintFilesToDiagQuads") (EApp (EApp (EApp (EApp (EVar "lintRunOf") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny"))) (EVar "paths")))
(DTypeSig true "projectMcpFindings" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LintedSource")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "projectMcpFindings" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny")) (EApp (EVar "projectJsonFindings") (EApp (EApp (EApp (EApp (EVar "lintRunOf") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny"))))
(DTypeSig true "runLintTool" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))
(DFunDef false "runLintTool" ((PVar "args")) (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: missing or invalid argument — require 'paths' (array of strings)")))) (arm (PCon "Some" (PVar "paths")) () (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "lintReadable") (EVar "paths")) (EVar "args")))))))
(DTypeSig false "lintReadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "lintReadable" ((PVar "paths") (PVar "args")) (EBlock (DoLet false false (PVar "disable") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "disable"))) (EVar "args"))) (DoLet false false (PVar "only") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "only"))) (EVar "args"))) (DoLet false false (PVar "deny") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "deny"))) (EVar "args"))) (DoLet false false (PRec "PackageSplit" ((rf "lintable" None) (rf "refused" None)) false) (EApp (EVar "splitByPackages") (EVar "paths"))) (DoLet false false (PVar "faulty") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "faultEntry") (EVar "fst"))) (EVar "refused"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "indexForRun") (EVar "False")) (EVar "only")) (EVar "disable")) (EVar "lintable")) (arm (PCon "Err" (PVar "faults")) () (EApp (EVar "failed") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EBinOp "++" (EVar "faulty") (EApp (EApp (EMethodRef "map") (EVar "faultEntry")) (EVar "faults"))))))) (arm (PCon "Ok" (PVar "idx")) () (EBlock (DoLet false false (PVar "quads") (EApp (EApp (EApp (EApp (EApp (EVar "lintPathsToDiagQuads") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "lintable"))) (DoLet false false (PVar "perFile") (EApp (EApp (EMethodRef "map") (EVar "dropQuadParse")) (EVar "quads"))) (DoLet false false (PVar "cross") (EApp (EApp (EApp (EApp (EApp (EVar "projectMcpFindings") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "quads"))) (DoLet false false (PVar "found") (EApp (EVar "cjAllToJson") (EBinOp "++" (EVar "faulty") (EApp (EApp (EVar "mergeProjectIntoTriples") (EVar "cross")) (EVar "perFile"))))) (DoExpr (EApp (EIf (EApp (EMethodRef "isEmpty") (EVar "faulty")) (EVar "succeeded") (EVar "failed")) (EApp (EVar "DiagnosticFiles") (EVar "found"))))))))))
