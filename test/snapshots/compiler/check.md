# META
source_lines=138
stages=DESUGAR,MARK
# SOURCE
-- Composed self-hosted front-end LOGIC — wires the stage ports into one
-- `runCheck`, the way bin/main.ml's `check` runs the OCaml pipeline:
--
--   parse → desugar → resolve → exhaust → typecheck
--
-- Run via the thin driver: medaka run compiler/entries/check_main.mdk <rt> <core> <src>
--
-- Output (location-free, so it diffs against the location-stripped oracles):
--   • if resolve reports errors, print them (sorted by the harness) and stop —
--     downstream stages can't run with unbound names;
--   • otherwise print guard-exhaustiveness warnings (exhaust, on the RAW AST)
--     followed by the inferred top-level schemes (typecheck, over core + prog).
--
-- A clean prelude-using program therefore prints exactly its === TYPES ===
-- schemes; a resolve fixture prints its resolve diagnostics; an exhaust fixture
-- prints its guard warning(s) ahead of the schemes.  runtime.mdk seeds the
-- extern signatures; core.mdk is the prelude prepended for resolve + typecheck.

-- LOGIC-ONLY module: the `main` + `withFiles`/`withCore`/`withTarget` driver
-- lives in `compiler/entries/check_main.mdk`.  A private `main` here could not be
-- imported, and an exported value `main` would initialise eagerly in every
-- program that references it.  This module exposes only `runCheck` + its
-- helpers, so it composes cleanly into compiler/tools/check_verb.mdk and the
-- batch/modules harnesses.

import frontend.ast.{Decl}
import frontend.parser.{parse}
import frontend.parse_cache.{parsePrelude}
import frontend.desugar.{desugar, desugarPrelude}
import support.util.{joinNl, joinNonEmpty, isNonEmptyL}
import frontend.resolve.{
  userModuleId, resolveErrorsReport, ResolvedProgram, openWalk, resolveFile,
  resolvedErrors, singleFileImportErrors
}
import frontend.resolve_error_text.{resErrorText}
import driver.diagnostics.{checkedGuardLines, internalFrontWalk}
import frontend.desugar_cache.{desugaredPrelude}
import types.typecheck.{
  defaultDriveInputs,
  checkOneToLinesWithRuntimeK,
  checkOneErrorsWithRuntime,
  entryReportFromDiags,
}
import types.publish.{TcReport}

-- exported so the batch typecheck harness's synthetic entry can pull this
-- module into a single union closure (does not change its inferred schemes),
-- and so compiler/entries/check_main.mdk + compiler/tools/check_verb.mdk can drive it.
export
runCheck : String -> String -> String -> String
runCheck rsrc csrc tsrc = runCheckFromDecls rsrc csrc (parse tsrc)

-- S-3/#164: `runCheck`'s body, parameterised over the already-parsed target
-- program — so a caller that already has `raw` in hand (e.g. `checkRoute`'s
-- single-module clean arm, which gets it real-span from the loader) does not
-- have to have `runCheck` re-parse `tsrc` from source.  `runCheck` itself
-- keeps its exact signature/behaviour (placeholder-loc `parse`) for every
-- other caller.
export
runCheckFromDecls : String -> String -> List Decl -> String
runCheckFromDecls rsrc csrc raw =
  let desugared = desugar raw
  let runtimeP = desugaredPrelude rsrc
  let coreP = parsePrelude csrc
  let importErrs = singleFileImportErrors desugared
  let importDiags = joinNl (map resErrorText importErrs)
  routeImportCheck importDiags rsrc csrc runtimeP coreP raw desugared
-- R3: check for imports of unknown modules before resolve so we emit
-- UnknownModule (right category) rather than falling through to a
-- spurious typecheck "Unbound variable".  In single-file mode there is
-- no loader, so any non-core import is by definition unknown.

routeImportCheck : String ->
  String ->
  String ->
  List Decl ->
  List Decl ->
  List Decl ->
  List Decl ->
  String
routeImportCheck "" rsrc csrc runtimeP coreP raw desugared =
  let resolved =
    resolveFile (internalFrontWalk [] rsrc csrc) userModuleId desugared
  resolveErrorsReport (resolvedErrors resolved) (_ =>
    cleanReport resolved runtimeP coreP raw)
routeImportCheck diags _ _ _ _ _ _ = diags

cleanReport : ResolvedProgram -> List Decl -> List Decl -> List Decl -> String
cleanReport resolved runtimeP coreP raw =
  let exWarns = checkedGuardLines (raw ++ runtimeP ++ coreP) raw
  -- The typecheck runs over the desugar cache's trees, keyed by the prelude
  -- sources (the value's walk, `internalFrontWalk`), so the core check is memoized:
  -- `analyzeFrom` already checked this prelude in this process, and a keyless
  -- check would redo it from scratch.  `desugaredPrelude src` is
  -- `desugar (parsePrelude src)`, the same tree.
  let schemes = checkOneToLinesWithRuntimeK defaultDriveInputs resolved
  joinNonEmpty exWarns schemes

-- G1 (SOUNDNESS): does the same front-end pipeline runCheck drives report ANY
-- error?  This is the exit-code predicate for the native CLI: runCheck returns a
-- REPORT string whose success path is a NON-empty signature dump, so "report
-- non-empty" is NOT "had an error".  checkHasErrors instead mirrors runCheck's
-- exact short-circuit ROUTING (single-file imports → resolve → typecheck) and
-- tests each error CATEGORY for content, reusing the same error
-- sources, while ignoring exhaustiveness WARNINGS (not errors) and the success
-- scheme dump.  Keeping this separate from runCheck leaves its stdout byte-
-- identical (the diff_native_cli gate stays green); only the exit code is gated.
export
checkHasErrors : String -> String -> String -> Bool
checkHasErrors rsrc csrc tsrc =
  let raw = parse tsrc
  let desugared = desugar raw
  let runtimeP = desugaredPrelude rsrc
  let coreP = parsePrelude csrc
  let importErrs = singleFileImportErrors desugared
  match importErrs
    _ :: _ => True
    [] =>
      let resolved =
        resolveFile
          (openWalk runtimeP (desugarPrelude coreP))
          userModuleId
          desugared
      isNonEmptyL (resolvedErrors resolved)
        || checkOneErrorsWithRuntime defaultDriveInputs resolved

-- ── multi-module `check` (DRIVER-COLLAPSE Phase 4, OPTION A) ───────────────
-- The unified `medaka check` path for IMPORT-BEARING files.  The CLI loads the
-- entry + its transitive imports (loadProgram, entry LAST in dependency-first
-- order), DESUGARS each and typechecks the graph ONCE; this renders that pass's
-- per-module diagnostics.  Imports are RESOLVED (vs the single-file path's
-- `UnknownModule`), mirroring how `build`/`run` route through loadProgram → the
-- multi-module typecheck.  Output mirrors runCheck's shape over the entry module.
-- The entry report is a projection of the drive's, never a second graph pass; its
-- warnings are rendered located by the caller from the same diagnostics.
export
checkModulesReport : TcReport -> String
checkModulesReport report = entryReportFromDiags report
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "parse_cache") ((mem "parsePrelude" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false) (mem "desugarPrelude" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinNonEmpty" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "userModuleId" false) (mem "resolveErrorsReport" false) (mem "ResolvedProgram" false) (mem "openWalk" false) (mem "resolveFile" false) (mem "resolvedErrors" false) (mem "singleFileImportErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "resErrorText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "checkedGuardLines" false) (mem "internalFrontWalk" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "checkOneToLinesWithRuntimeK" false) (mem "checkOneErrorsWithRuntime" false) (mem "entryReportFromDiags" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false))))
(DTypeSig true "runCheck" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "runCheck" ((PVar "rsrc") (PVar "csrc") (PVar "tsrc")) (EApp (EApp (EApp (EVar "runCheckFromDecls") (EVar "rsrc")) (EVar "csrc")) (EApp (EVar "parse") (EVar "tsrc"))))
(DTypeSig true "runCheckFromDecls" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "runCheckFromDecls" ((PVar "rsrc") (PVar "csrc") (PVar "raw")) (EBlock (DoLet false false (PVar "desugared") (EApp (EVar "desugar") (EVar "raw"))) (DoLet false false (PVar "runtimeP") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreP") (EApp (EVar "parsePrelude") (EVar "csrc"))) (DoLet false false (PVar "importErrs") (EApp (EVar "singleFileImportErrors") (EVar "desugared"))) (DoLet false false (PVar "importDiags") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "resErrorText")) (EVar "importErrs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeImportCheck") (EVar "importDiags")) (EVar "rsrc")) (EVar "csrc")) (EVar "runtimeP")) (EVar "coreP")) (EVar "raw")) (EVar "desugared")))))
(DTypeSig false "routeImportCheck" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))))))
(DFunDef false "routeImportCheck" ((PLit (LString "")) (PVar "rsrc") (PVar "csrc") (PVar "runtimeP") (PVar "coreP") (PVar "raw") (PVar "desugared")) (EBlock (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EApp (EVar "internalFrontWalk") (EListLit)) (EVar "rsrc")) (EVar "csrc"))) (EVar "userModuleId")) (EVar "desugared"))) (DoExpr (EApp (EApp (EVar "resolveErrorsReport") (EApp (EVar "resolvedErrors") (EVar "resolved"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "cleanReport") (EVar "resolved")) (EVar "runtimeP")) (EVar "coreP")) (EVar "raw")))))))
(DFunDef false "routeImportCheck" ((PVar "diags") PWild PWild PWild PWild PWild PWild) (EVar "diags"))
(DTypeSig false "cleanReport" (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "cleanReport" ((PVar "resolved") (PVar "runtimeP") (PVar "coreP") (PVar "raw")) (EBlock (DoLet false false (PVar "exWarns") (EApp (EApp (EVar "checkedGuardLines") (EBinOp "++" (EBinOp "++" (EVar "raw") (EVar "runtimeP")) (EVar "coreP"))) (EVar "raw"))) (DoLet false false (PVar "schemes") (EApp (EApp (EVar "checkOneToLinesWithRuntimeK") (EVar "defaultDriveInputs")) (EVar "resolved"))) (DoExpr (EApp (EApp (EVar "joinNonEmpty") (EVar "exWarns")) (EVar "schemes")))))
(DTypeSig true "checkHasErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "checkHasErrors" ((PVar "rsrc") (PVar "csrc") (PVar "tsrc")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "parse") (EVar "tsrc"))) (DoLet false false (PVar "desugared") (EApp (EVar "desugar") (EVar "raw"))) (DoLet false false (PVar "runtimeP") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreP") (EApp (EVar "parsePrelude") (EVar "csrc"))) (DoLet false false (PVar "importErrs") (EApp (EVar "singleFileImportErrors") (EVar "desugared"))) (DoExpr (EMatch (EVar "importErrs") (arm (PCons PWild PWild) () (EVar "True")) (arm (PList) () (EBlock (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EVar "openWalk") (EVar "runtimeP")) (EApp (EVar "desugarPrelude") (EVar "coreP")))) (EVar "userModuleId")) (EVar "desugared"))) (DoExpr (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "resolvedErrors") (EVar "resolved"))) (EApp (EApp (EVar "checkOneErrorsWithRuntime") (EVar "defaultDriveInputs")) (EVar "resolved"))))))))))
(DTypeSig true "checkModulesReport" (TyFun (TyCon "TcReport") (TyCon "String")))
(DFunDef false "checkModulesReport" ((PVar "report")) (EApp (EVar "entryReportFromDiags") (EVar "report")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false))))
(DUse false (UseGroup ("frontend" "parse_cache") ((mem "parsePrelude" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false) (mem "desugarPrelude" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "joinNonEmpty" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "userModuleId" false) (mem "resolveErrorsReport" false) (mem "ResolvedProgram" false) (mem "openWalk" false) (mem "resolveFile" false) (mem "resolvedErrors" false) (mem "singleFileImportErrors" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "resErrorText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "checkedGuardLines" false) (mem "internalFrontWalk" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "checkOneToLinesWithRuntimeK" false) (mem "checkOneErrorsWithRuntime" false) (mem "entryReportFromDiags" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false))))
(DTypeSig true "runCheck" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "runCheck" ((PVar "rsrc") (PVar "csrc") (PVar "tsrc")) (EApp (EApp (EApp (EVar "runCheckFromDecls") (EVar "rsrc")) (EVar "csrc")) (EApp (EVar "parse") (EVar "tsrc"))))
(DTypeSig true "runCheckFromDecls" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "runCheckFromDecls" ((PVar "rsrc") (PVar "csrc") (PVar "raw")) (EBlock (DoLet false false (PVar "desugared") (EApp (EVar "desugar") (EVar "raw"))) (DoLet false false (PVar "runtimeP") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreP") (EApp (EVar "parsePrelude") (EVar "csrc"))) (DoLet false false (PVar "importErrs") (EApp (EVar "singleFileImportErrors") (EVar "desugared"))) (DoLet false false (PVar "importDiags") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "resErrorText")) (EVar "importErrs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "routeImportCheck") (EVar "importDiags")) (EVar "rsrc")) (EVar "csrc")) (EVar "runtimeP")) (EVar "coreP")) (EVar "raw")) (EVar "desugared")))))
(DTypeSig false "routeImportCheck" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))))))
(DFunDef false "routeImportCheck" ((PLit (LString "")) (PVar "rsrc") (PVar "csrc") (PVar "runtimeP") (PVar "coreP") (PVar "raw") (PVar "desugared")) (EBlock (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EApp (EVar "internalFrontWalk") (EListLit)) (EVar "rsrc")) (EVar "csrc"))) (EVar "userModuleId")) (EVar "desugared"))) (DoExpr (EApp (EApp (EVar "resolveErrorsReport") (EApp (EVar "resolvedErrors") (EVar "resolved"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "cleanReport") (EVar "resolved")) (EVar "runtimeP")) (EVar "coreP")) (EVar "raw")))))))
(DFunDef false "routeImportCheck" ((PVar "diags") PWild PWild PWild PWild PWild PWild) (EVar "diags"))
(DTypeSig false "cleanReport" (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "cleanReport" ((PVar "resolved") (PVar "runtimeP") (PVar "coreP") (PVar "raw")) (EBlock (DoLet false false (PVar "exWarns") (EApp (EApp (EVar "checkedGuardLines") (EBinOp "++" (EBinOp "++" (EVar "raw") (EVar "runtimeP")) (EVar "coreP"))) (EVar "raw"))) (DoLet false false (PVar "schemes") (EApp (EApp (EVar "checkOneToLinesWithRuntimeK") (EVar "defaultDriveInputs")) (EVar "resolved"))) (DoExpr (EApp (EApp (EVar "joinNonEmpty") (EVar "exWarns")) (EVar "schemes")))))
(DTypeSig true "checkHasErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "checkHasErrors" ((PVar "rsrc") (PVar "csrc") (PVar "tsrc")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "parse") (EVar "tsrc"))) (DoLet false false (PVar "desugared") (EApp (EVar "desugar") (EVar "raw"))) (DoLet false false (PVar "runtimeP") (EApp (EVar "desugaredPrelude") (EVar "rsrc"))) (DoLet false false (PVar "coreP") (EApp (EVar "parsePrelude") (EVar "csrc"))) (DoLet false false (PVar "importErrs") (EApp (EVar "singleFileImportErrors") (EVar "desugared"))) (DoExpr (EMatch (EVar "importErrs") (arm (PCons PWild PWild) () (EVar "True")) (arm (PList) () (EBlock (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EApp (EApp (EVar "openWalk") (EVar "runtimeP")) (EApp (EVar "desugarPrelude") (EVar "coreP")))) (EVar "userModuleId")) (EVar "desugared"))) (DoExpr (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "resolvedErrors") (EVar "resolved"))) (EApp (EApp (EVar "checkOneErrorsWithRuntime") (EVar "defaultDriveInputs")) (EVar "resolved"))))))))))
(DTypeSig true "checkModulesReport" (TyFun (TyCon "TcReport") (TyCon "String")))
(DFunDef false "checkModulesReport" ((PVar "report")) (EApp (EVar "entryReportFromDiags") (EVar "report")))
