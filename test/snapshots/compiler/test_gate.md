# META
source_lines=154
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_gate.mdk — how a target is judged before any of its tests
-- run: its trust, and the refusal it earns.
--
-- The judgements that need no elaboration are made here; those read off a drive
-- (`singleFileGate`, `gatedDrive`) are in `tools/test_trees.mdk`, beside the
-- trees that drive yields.

import frontend.ast.{Decl}
import tools.target_parse.{TestTarget}
import frontend.resolve.{ResolvedProgram, resolvedErrorsByFile}
import frontend.resolve_trust.{TrustClasses}
import driver.loader.{
  modIdToPath, LoadError, readSource, projectTrust, heldTrust, EntryTrust,
  entryTrust, heldEntryTrust
}
import tools.probe_transcript.{testPolicyRef}
import support.ordmap.{OrdMap, omLookup}
import driver.diagnostics.{loadErrorDiags, Diag(..), diagIsError, diagIdKind}
import driver.stdlib_exports.{hintResErrorPairs, stdlibExportsReader}
import driver.stage_diags.{diagOfResError}
import driver.diag_text.{ppDiagOrBare, ppDiagCliLines, srcLinesArr}
import driver.judge_text.{judgeText}
import support.util.{joinNl, isNonEmptyL}

-- Setup failures have no structured location; diagnostic failures retain per-file source.
-- lint-disable-next-line rule-clone-type
public export data TestReportError =
  | TestSetupError String
  | TestDiagnosticError (List (String, String, List Diag))

export
renderTestReportError : TestReportError -> String
renderTestReportError (TestSetupError text) = text
renderTestReportError (TestDiagnosticError triples) =
  joinNl (flatMap renderFileErrors triples)

renderFileErrors : (String, String, List Diag) -> List String
renderFileErrors (path, src, diags) =
  -- #2044: split the source ONCE, not once per diagnostic.
  map
    (ppDiagOrBare (ppDiagCliLines (srcLinesArr src) path))
    (filter diagIsError diags)

-- The trust judgement of a test target: `check`'s, and the held one when the
-- run is held to a policy.
export
targetTrust : String -> String -> <IO> EntryTrust
targetTrust target stdlibDir = match !testPolicyRef
  Some _ => heldEntryTrust target stdlibDir
  None => entryTrust target stdlibDir

-- `targetTrust` for a loaded graph.
export
graphTrust : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (List String, TrustClasses)
graphTrust target roots stdlibDir mods = match !testPolicyRef
  Some _ => heldTrust target roots stdlibDir mods
  None => projectTrust target roots stdlibDir mods

-- A load failure as the diagnostics `analyzeProject` attributes to it: a parse
-- failure to the module that owns it, anything else (unknown module, cycle,
-- unreadable file, package fault) to the entry.
export
loadFailure : String -> String -> LoadError -> <IO> TestReportError
loadFailure stdlibDir target le =
  let tsrc = resultOr "" (readSource target)
  let (file, src, ds) =
    loadErrorDiags (judgeText stdlibDir) (Some stdlibDir) tsrc target le
  TestDiagnosticError [(file, src, ds)]

export
diagnosticGate : OrdMap String ->
  List (String, List Diag) ->
  Option TestReportError
diagnosticGate sources results =
  let triples =
    map
      ((path, ds) => (
        path,
        option "" identity (omLookup path sources),
        ds,
      ))
      results
  if isNonEmptyL (filter diagIsError (flatMap ((_, _, ds) => ds) triples)) then
    Some (TestDiagnosticError triples)
  else
    None

-- Resolve's verdict alone over a loaded graph: the errors of [written], the
-- graph as `prepareMulti` resolved it, each against its own file.  It gates a
-- target whose typecheck a group probe already made (`heldByGroup`); nothing is
-- elaborated.  An unbound name carries `check`'s import remedy
-- (`hintResErrorPairs`).
export
resolveGate : List String ->
  OrdMap String ->
  List (String, String, List Decl) ->
  ResolvedProgram ->
  <IO> Option TestReportError
resolveGate roots sources mods written =
  diagnosticGate
    sources
    (map
      ((file, errs) => (file, map diagOfResError errs))
      (hintResErrorPairs
        (stdlibExportsReader roots)
        (resolvedErrorsByFile (map modIdToPath mods) written)))

-- What a gate's refusal prints: [err]'s diagnostics under the line that says
-- which kind of fault refused the file.
export
gateRefusal : TestTarget -> TestReportError -> String
gateRefusal target err =
  let text = renderTestReportError err
  if namesAlone err then
    nameGateFail target.path text
  else
    typecheckGateFail target.path text

typecheckGateFail : String -> String -> String
typecheckGateFail target errText = "\{typecheckGateHead target}\n\{errText}"

-- The first line of `typecheckGateFail`, which a directory run reads off a
-- child's stderr to tell a file that failed its typecheck from a dead runner.
export
typecheckGateHead : String -> String
typecheckGateHead target =
  "type error in \{target}; `medaka test` requires it to `medaka check` first:"

-- The refusal of a file whose names do not resolve: a scope fault is not
-- called a type error.
nameGateFail : String -> String -> String
nameGateFail target errText = "\{nameGateHead target}\n\{errText}"

-- The first line of `nameGateFail`; a directory run reads it as it reads
-- `typecheckGateHead`.
export
nameGateHead : String -> String
nameGateHead target =
  "name error in \{target}; `medaka test` requires its names to resolve, as `medaka check` reports:"

-- Is every error of [err] one of resolve's?
namesAlone : TestReportError -> Bool
namesAlone (TestSetupError _) = False
namesAlone (TestDiagnosticError triples) =
  match filter diagIsError (flatMap ((_, _, ds) => ds) triples)
    [] => False
    errors => all isNameDiag errors

isNameDiag : Diag -> Bool
isNameDiag (Diag _ ident _ _ _ _ _) = diagIdKind ident == "resolve"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "resolvedErrorsByFile" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClasses" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "modIdToPath" false) (mem "LoadError" false) (mem "readSource" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "EntryTrust" false) (mem "entryTrust" false) (mem "heldEntryTrust" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testPolicyRef" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "loadErrorDiags" false) (mem "Diag" true) (mem "diagIsError" false) (mem "diagIdKind" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrorPairs" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "diagOfResError" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagOrBare" false) (mem "ppDiagCliLines" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "isNonEmptyL" false))))
(DData Public "TestReportError" () ((variant "TestSetupError" (ConPos (TyCon "String"))) (variant "TestDiagnosticError" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) ())
(DTypeSig true "renderTestReportError" (TyFun (TyCon "TestReportError") (TyCon "String")))
(DFunDef false "renderTestReportError" ((PCon "TestSetupError" (PVar "text"))) (EVar "text"))
(DFunDef false "renderTestReportError" ((PCon "TestDiagnosticError" (PVar "triples"))) (EApp (EVar "joinNl") (EApp (EApp (EVar "flatMap") (EVar "renderFileErrors")) (EVar "triples"))))
(DTypeSig false "renderFileErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EVar "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path")))) (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig true "targetTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "targetTrust" ((PVar "target") (PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "heldEntryTrust") (EVar "target")) (EVar "stdlibDir"))) (arm (PCon "None") () (EApp (EApp (EVar "entryTrust") (EVar "target")) (EVar "stdlibDir")))))
(DTypeSig true "graphTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "graphTrust" ((PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "mods")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods")))))
(DTypeSig true "loadFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "TestReportError"))))))
(DFunDef false "loadFailure" ((PVar "stdlibDir") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readSource") (EVar "target")))) (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "ds")) (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorDiags") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "file") (EVar "src") (EVar "ds")))))))
(DTypeSig true "diagnosticGate" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "Option") (TyCon "TestReportError")))))
(DFunDef false "diagnosticGate" ((PVar "sources") (PVar "results")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))) (EVar "ds")))) (EVar "results"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples")))) (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EVar "triples"))) (EVar "None")))))
(DTypeSig true "resolveGate" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError"))))))))
(DFunDef false "resolveGate" ((PVar "roots") (PVar "sources") (PVar "mods") (PVar "written")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EVar "map") (EVar "diagOfResError")) (EVar "errs"))))) (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EVar "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "written"))))))
(DTypeSig true "gateRefusal" (TyFun (TyCon "TestTarget") (TyFun (TyCon "TestReportError") (TyCon "String"))))
(DFunDef false "gateRefusal" ((PVar "target") (PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "renderTestReportError") (EVar "err"))) (DoExpr (EIf (EApp (EVar "namesAlone") (EVar "err")) (EApp (EApp (EVar "nameGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text")) (EApp (EApp (EVar "typecheckGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text"))))))
(DTypeSig false "typecheckGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typecheckGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "typecheckGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig true "typecheckGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typecheckGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "type error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires it to `medaka check` first:"))))
(DTypeSig false "nameGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "nameGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig true "nameGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nameGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires its names to resolve, as `medaka check` reports:"))))
(DTypeSig false "namesAlone" (TyFun (TyCon "TestReportError") (TyCon "Bool")))
(DFunDef false "namesAlone" ((PCon "TestSetupError" PWild)) (EVar "False"))
(DFunDef false "namesAlone" ((PCon "TestDiagnosticError" (PVar "triples"))) (EMatch (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples"))) (arm (PList) () (EVar "False")) (arm (PVar "errors") () (EApp (EApp (EVar "all") (EVar "isNameDiag")) (EVar "errors")))))
(DTypeSig false "isNameDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameDiag" ((PCon "Diag" PWild (PVar "ident") PWild PWild PWild PWild PWild)) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "ident")) (ELit (LString "resolve"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "resolvedErrorsByFile" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClasses" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "modIdToPath" false) (mem "LoadError" false) (mem "readSource" false) (mem "projectTrust" false) (mem "heldTrust" false) (mem "EntryTrust" false) (mem "entryTrust" false) (mem "heldEntryTrust" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testPolicyRef" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "loadErrorDiags" false) (mem "Diag" true) (mem "diagIsError" false) (mem "diagIdKind" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "hintResErrorPairs" false) (mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "stage_diags") ((mem "diagOfResError" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagOrBare" false) (mem "ppDiagCliLines" false) (mem "srcLinesArr" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "isNonEmptyL" false))))
(DData Public "TestReportError" () ((variant "TestSetupError" (ConPos (TyCon "String"))) (variant "TestDiagnosticError" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))) ())
(DTypeSig true "renderTestReportError" (TyFun (TyCon "TestReportError") (TyCon "String")))
(DFunDef false "renderTestReportError" ((PCon "TestSetupError" (PVar "text"))) (EVar "text"))
(DFunDef false "renderTestReportError" ((PCon "TestDiagnosticError" (PVar "triples"))) (EApp (EVar "joinNl") (EApp (EApp (EDictApp "flatMap") (EVar "renderFileErrors")) (EVar "triples"))))
(DTypeSig false "renderFileErrors" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderFileErrors" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppDiagOrBare") (EApp (EApp (EVar "ppDiagCliLines") (EApp (EVar "srcLinesArr") (EVar "src"))) (EVar "path")))) (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig true "targetTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "targetTrust" ((PVar "target") (PVar "stdlibDir")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "heldEntryTrust") (EVar "target")) (EVar "stdlibDir"))) (arm (PCon "None") () (EApp (EApp (EVar "entryTrust") (EVar "target")) (EVar "stdlibDir")))))
(DTypeSig true "graphTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "graphTrust" ((PVar "target") (PVar "roots") (PVar "stdlibDir") (PVar "mods")) (EMatch (EUnOp "!" (EVar "testPolicyRef")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "heldTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "projectTrust") (EVar "target")) (EVar "roots")) (EVar "stdlibDir")) (EVar "mods")))))
(DTypeSig true "loadFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "TestReportError"))))))
(DFunDef false "loadFailure" ((PVar "stdlibDir") (PVar "target") (PVar "le")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "readSource") (EVar "target")))) (DoLet false false (PTuple (PVar "file") (PVar "src") (PVar "ds")) (EApp (EApp (EApp (EApp (EApp (EVar "loadErrorDiags") (EApp (EVar "judgeText") (EVar "stdlibDir"))) (EApp (EVar "Some") (EVar "stdlibDir"))) (EVar "tsrc")) (EVar "target")) (EVar "le"))) (DoExpr (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "file") (EVar "src") (EVar "ds")))))))
(DTypeSig true "diagnosticGate" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "Option") (TyCon "TestReportError")))))
(DFunDef false "diagnosticGate" ((PVar "sources") (PVar "results")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "ds"))) (ETuple (EVar "path") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))) (EVar "ds")))) (EVar "results"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples")))) (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EVar "triples"))) (EVar "None")))))
(DTypeSig true "resolveGate" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResolvedProgram") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestReportError"))))))))
(DFunDef false "resolveGate" ((PVar "roots") (PVar "sources") (PVar "mods") (PVar "written")) (EApp (EApp (EVar "diagnosticGate") (EVar "sources")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "errs"))) (ETuple (EVar "file") (EApp (EApp (EMethodRef "map") (EVar "diagOfResError")) (EVar "errs"))))) (EApp (EApp (EVar "hintResErrorPairs") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EApp (EApp (EVar "resolvedErrorsByFile") (EApp (EApp (EMethodRef "map") (EVar "modIdToPath")) (EVar "mods"))) (EVar "written"))))))
(DTypeSig true "gateRefusal" (TyFun (TyCon "TestTarget") (TyFun (TyCon "TestReportError") (TyCon "String"))))
(DFunDef false "gateRefusal" ((PVar "target") (PVar "err")) (EBlock (DoLet false false (PVar "text") (EApp (EVar "renderTestReportError") (EVar "err"))) (DoExpr (EIf (EApp (EVar "namesAlone") (EVar "err")) (EApp (EApp (EVar "nameGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text")) (EApp (EApp (EVar "typecheckGateFail") (EFieldAccess (EVar "target") "path")) (EVar "text"))))))
(DTypeSig false "typecheckGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "typecheckGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "typecheckGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig true "typecheckGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typecheckGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "type error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires it to `medaka check` first:"))))
(DTypeSig false "nameGateFail" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nameGateFail" ((PVar "target") (PVar "errText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "nameGateHead") (EVar "target")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "errText"))) (ELit (LString ""))))
(DTypeSig true "nameGateHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "nameGateHead" ((PVar "target")) (EBinOp "++" (EBinOp "++" (ELit (LString "name error in ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "; `medaka test` requires its names to resolve, as `medaka check` reports:"))))
(DTypeSig false "namesAlone" (TyFun (TyCon "TestReportError") (TyCon "Bool")))
(DFunDef false "namesAlone" ((PCon "TestSetupError" PWild)) (EVar "False"))
(DFunDef false "namesAlone" ((PCon "TestDiagnosticError" (PVar "triples"))) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild (PVar "ds"))) (EVar "ds"))) (EVar "triples"))) (arm (PList) () (EVar "False")) (arm (PVar "errors") () (EApp (EApp (EDictApp "all") (EVar "isNameDiag")) (EVar "errors")))))
(DTypeSig false "isNameDiag" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isNameDiag" ((PCon "Diag" PWild (PVar "ident") PWild PWild PWild PWild PWild)) (EBinOp "==" (EApp (EVar "diagIdKind") (EVar "ident")) (ELit (LString "resolve"))))
