# META
source_lines=86
stages=DESUGAR,MARK
# SOURCE
import tools.run_args.{RunEngine(..)}
import tools.vm_run.{runVmProgram}
import tools.vm_report.{VmReportSpec(..)}
import eval.eval.{
  evalModulesOutputRunFacts, currentEvalFile, runJsonMode, pendingRunDiags
}
import driver.diagnostics.{
  Diag, Severity(..), readFileSafe, mainEntryError, ppMainEntryError,
  renderTripleWarnings, flushRunEnvelope, peekRunEnvelopeFields, mkDiag
}
import support.diag_codes.{DiagCode(..)}
import types.program_facts.{ProgramFacts}
import types.tc_types.{DriveOutputs}
import frontend.ast.{Decl}
import string.{join}

-- The caller supplies checked, elaborated trees and their accumulated warnings.
-- Abort callbacks retain the CLI's exit and deferred-notice policy.
export
finishRun : RunEngine ->
  String ->
  List (String, String) ->
  List String ->
  DriveOutputs ->
  List Decl ->
  String ->
  Bool ->
  ProgramFacts ->
  (List Decl, List (String, List Decl)) ->
  Option (String, List Decl) ->
  List (String, String, List Diag) ->
  (String -> <IO> Unit) ->
  (List (String, String, List Diag) -> <IO> Unit) ->
  (Unit -> <IO> Unit) ->
  <IO> Unit
finishRun engine stdlibRoot paths arguments outputs runtime target jsonMode facts elaborated entry cohWarns abort abortJson postPerf =
  let tsrc = readFileSafe target
  let _ = match entry
    Some (_, edecls) => match mainEntryError edecls
      Some d => match jsonMode
        True => abortJson [(target, tsrc, [d])]
        False => abort (ppMainEntryError tsrc target d)
      None => ()
    None => ()
  let _ =
    if jsonMode then
      pendingRunDiags := filter ((_, _, diags) => not (isEmpty diags)) cohWarns
    else match flatMap renderTripleWarnings cohWarns
      [] => ()
      lines => ePutStrLn (join "\n" lines)
  currentEvalFile := target
  runJsonMode := jsonMode
  match engine
    EvalEngine =>
      putStr (evalModulesOutputRunFacts facts (fst elaborated) (snd elaborated))
    VmEngine =>
      match (runVmProgram
        stdlibRoot
        paths
        (if jsonMode then
          Some (VmReportSpec target !pendingRunDiags (peekRunEnvelopeFields ()))
        else
          None)
        arguments
        outputs
        runtime
        facts
        elaborated)
        Ok () => ()
        Err reason =>
          if jsonMode then
            abortJson
              (!pendingRunDiags
                ++ [
                  (
                    target,
                    tsrc,
                    [mkDiag SevError EVmFailure ("VM: " ++ reason) None],
                  ),
                ])
          else
            abort ("VM: " ++ reason)
  -- Timings must enter the sink before the final envelope drains it.
  let _ = postPerf ()
  -- Runtime aborts do not return; only clean execution reaches this flush.
  if jsonMode then flushRunEnvelope !pendingRunDiags
# DESUGAR
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "runVmProgram" false))))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" true))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesOutputRunFacts" false) (mem "currentEvalFile" false) (mem "runJsonMode" false) (mem "pendingRunDiags" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "readFileSafe" false) (mem "mainEntryError" false) (mem "ppMainEntryError" false) (mem "renderTripleWarnings" false) (mem "flushRunEnvelope" false) (mem "peekRunEnvelopeFields" false) (mem "mkDiag" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DTypeSig true "finishRun" (TyFun (TyCon "RunEngine") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyCon "Unit"))))))))))))))))))
(DFunDef false "finishRun" ((PVar "engine") (PVar "stdlibRoot") (PVar "paths") (PVar "arguments") (PVar "outputs") (PVar "runtime") (PVar "target") (PVar "jsonMode") (PVar "facts") (PVar "elaborated") (PVar "entry") (PVar "cohWarns") (PVar "abort") (PVar "abortJson") (PVar "postPerf")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EVar "readFileSafe") (EVar "target"))) (DoLet false false PWild (EMatch (EVar "entry") (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EMatch (EApp (EVar "mainEntryError") (EVar "edecls")) (arm (PCon "Some" (PVar "d")) () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "abortJson") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EVar "d")))))) (arm (PCon "False") () (EApp (EVar "abort") (EApp (EApp (EApp (EVar "ppMainEntryError") (EVar "tsrc")) (EVar "target")) (EVar "d")))))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false PWild (EIf (EVar "jsonMode") (EApp (EApp (EVar "setRef") (EVar "pendingRunDiags")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild PWild (PVar "diags"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "diags"))))) (EVar "cohWarns"))) (EMatch (EApp (EApp (EVar "flatMap") (EVar "renderTripleWarnings")) (EVar "cohWarns")) (arm (PList) () (ELit LUnit)) (arm (PVar "lines") () (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "runJsonMode")) (EVar "jsonMode"))) (DoExpr (EMatch (EVar "engine") (arm (PCon "EvalEngine") () (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "evalModulesOutputRunFacts") (EVar "facts")) (EApp (EVar "fst") (EVar "elaborated"))) (EApp (EVar "snd") (EVar "elaborated"))))) (arm (PCon "VmEngine") () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runVmProgram") (EVar "stdlibRoot")) (EVar "paths")) (EIf (EVar "jsonMode") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VmReportSpec") (EVar "target")) (EUnOp "!" (EVar "pendingRunDiags"))) (EApp (EVar "peekRunEnvelopeFields") (ELit LUnit)))) (EVar "None"))) (EVar "arguments")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "elaborated")) (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EIf (EVar "jsonMode") (EApp (EVar "abortJson") (EBinOp "++" (EUnOp "!" (EVar "pendingRunDiags")) (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EVmFailure")) (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))) (EVar "None"))))))) (EApp (EVar "abort") (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))))))))) (DoLet false false PWild (EApp (EVar "postPerf") (ELit LUnit))) (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags"))) (ELit LUnit)))))
# MARK
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "runVmProgram" false))))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" true))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesOutputRunFacts" false) (mem "currentEvalFile" false) (mem "runJsonMode" false) (mem "pendingRunDiags" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "Severity" true) (mem "readFileSafe" false) (mem "mainEntryError" false) (mem "ppMainEntryError" false) (mem "renderTripleWarnings" false) (mem "flushRunEnvelope" false) (mem "peekRunEnvelopeFields" false) (mem "mkDiag" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DTypeSig true "finishRun" (TyFun (TyCon "RunEngine") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyCon "Unit"))))))))))))))))))
(DFunDef false "finishRun" ((PVar "engine") (PVar "stdlibRoot") (PVar "paths") (PVar "arguments") (PVar "outputs") (PVar "runtime") (PVar "target") (PVar "jsonMode") (PVar "facts") (PVar "elaborated") (PVar "entry") (PVar "cohWarns") (PVar "abort") (PVar "abortJson") (PVar "postPerf")) (EBlock (DoLet false false (PVar "tsrc") (EApp (EVar "readFileSafe") (EVar "target"))) (DoLet false false PWild (EMatch (EVar "entry") (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EMatch (EApp (EVar "mainEntryError") (EVar "edecls")) (arm (PCon "Some" (PVar "d")) () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "abortJson") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EVar "d")))))) (arm (PCon "False") () (EApp (EVar "abort") (EApp (EApp (EApp (EVar "ppMainEntryError") (EVar "tsrc")) (EVar "target")) (EVar "d")))))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false PWild (EIf (EVar "jsonMode") (EApp (EApp (EVar "setRef") (EVar "pendingRunDiags")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild PWild (PVar "diags"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "diags"))))) (EVar "cohWarns"))) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleWarnings")) (EVar "cohWarns")) (arm (PList) () (ELit LUnit)) (arm (PVar "lines") () (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "runJsonMode")) (EVar "jsonMode"))) (DoExpr (EMatch (EVar "engine") (arm (PCon "EvalEngine") () (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "evalModulesOutputRunFacts") (EVar "facts")) (EApp (EVar "fst") (EVar "elaborated"))) (EApp (EVar "snd") (EVar "elaborated"))))) (arm (PCon "VmEngine") () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runVmProgram") (EVar "stdlibRoot")) (EVar "paths")) (EIf (EVar "jsonMode") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VmReportSpec") (EVar "target")) (EUnOp "!" (EVar "pendingRunDiags"))) (EApp (EVar "peekRunEnvelopeFields") (ELit LUnit)))) (EVar "None"))) (EVar "arguments")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "elaborated")) (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EIf (EVar "jsonMode") (EApp (EVar "abortJson") (EBinOp "++" (EUnOp "!" (EVar "pendingRunDiags")) (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EVmFailure")) (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))) (EVar "None"))))))) (EApp (EVar "abort") (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))))))))) (DoLet false false PWild (EApp (EVar "postPerf") (ELit LUnit))) (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags"))) (ELit LUnit)))))
