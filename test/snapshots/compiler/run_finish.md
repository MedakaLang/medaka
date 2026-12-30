# META
source_lines=198
stages=DESUGAR,MARK
# SOURCE
import tools.run_args.{RunEngine(..)}
import tools.vm_run.{
  RunProgram(..), PreparedVm, runPreparedReporting, prepareRunVm, LinkVerdict,
  ServedStdlib
}
import tools.vm_report.{VmReportSpec(..)}
import eval.eval.{
  evalModulesOutputRunFacts, currentEvalFile, runJsonMode, pendingRunDiags
}
import driver.loader.{clearLoadedSourceRecords}
import types.module_interface.{retainModuleInterfaces}
import driver.main_autoprint.{executedFromReport, heldEntryMain}
import types.effect_domain.{Param}
import types.capability_manifest.{EntryKey}
import types.program_facts.{factsOfChecked, withSibling}
import types.publish.{TcReport(..)}
import driver.diagnostics.{FrontOutput(..), Diag, Severity(..), mkDiag}
import driver.diag_text.{readFileSafe}
import driver.run_envelope.{flushRunEnvelope, peekRunEnvelopeFields}
import driver.diag_report.{renderTripleWarnings}
import driver.main_shape.{mainEntryError, ppMainEntryError}
import support.diag_codes.{DiagCode(..)}
import support.stage_count.{stageReport}
import frontend.ast.{Decl, SiblingPair}
import string.{join}

-- What the `run` verb was asked for: the engine, the stdlib root the loader read
-- the library modules from, the program's own arguments, the entry file and
-- whether `--json` was given; for the VM, the link verdict read before the drive
-- (`runLinkVerdict`) and the stdlib modules that drive served, if it did.
-- [keep] is handed the warnings a VM run printed and the object it prepared,
-- before the program starts.  [confine] is the driver's last step before the
-- program's first: it hands the run's policy to the kernel.  [perfSince] is when
-- the run started, if its `[perf]` table is printed as it goes and still lacks its
-- total row.
public export data RunOptions = RunOptions {
  engine : RunEngine,
  saveProbe : Option (PreparedVm -> <IO> Result String Unit),
  keep : String -> PreparedVm -> <IO> Unit,
  confine : Unit -> <IO, FFI "c"> Unit,
  perfSince : Option Float,
  stdlibRoot : String,
  arguments : List String,
  target : String,
  jsonMode : Bool,
  link : Result String LinkVerdict,
  served : Option ServedStdlib,
}

-- The runtime's entries (runtime/medaka_rt.c) around a program run in this process.
-- A panic, a division by zero, a stack overflow and `exit` end the process there,
-- so the runtime prints what the driver prints after a program that returns: the
-- total row, counted from the second argument unless that is negative, and the
-- first argument, the `[stage]` lines.
extern medakaRunStarts : String -> Float -> <FFI "c"> Unit

extern medakaRunEnded : Unit -> <FFI "c"> Unit

-- Runs [start], the program, with the run's report left to the runtime meanwhile.
reportingAtExit : RunOptions -> (Unit -> <IO, FFI "c"> a) -> <IO, FFI "c"> a
reportingAtExit options start =
  medakaRunStarts (stageReport ()) (optionOr (0.0 - 1.0) options.perfSince)
  let result = start ()
  medakaRunEnded ()
  result

-- A full redrive and a served drive both execute the trees and use the facts
-- from their own report.  [held] gives, from the program's effect domains, the
-- file bounds the run is held to: those of the policy it was started under.
export
checkedRunProgram : List (String, String) ->
  List Decl ->
  List SiblingPair ->
  EntryKey ->
  (List (String, Param) -> List (String, List String)) ->
  (List Decl, List (String, List Decl)) ->
  FrontOutput a ->
  Result String RunProgram
checkedRunProgram paths runtime siblings driver held source front =
  match front.foReport.trChecked
    None =>
      Err "internal error: the typecheck published no checked program to run"
    Some checked => do
      (core, modules) <- executedFromReport front.foReport driver source
      Ok RunProgram {
        paths = paths,
        outputs = front.foOutputs,
        runtime = runtime,
        facts = withSibling siblings (factsOfChecked front.foOutputs checked),
        core = core,
        modules = heldEntryMain (held front.foOutputs.doEffectDomains) modules,
      }

-- Aborts when the entry module holds no `main` a run can start.
export
refuseMain : String ->
  Bool ->
  Option (String, List Decl) ->
  (String -> <IO> Unit) ->
  (List (String, String, List Diag) -> <IO> Unit) ->
  <IO> Unit
refuseMain target jsonMode entry abort abortJson =
  match andThen entry ((_, edecls) => mainEntryError edecls)
    None => ()
    Some d =>
      let tsrc = readFileSafe target
      if jsonMode then
        abortJson [(target, tsrc, [d])]
      else
        abort (ppMainEntryError tsrc target d)

-- The caller supplies the checked program and its accumulated warnings.
-- Abort callbacks retain the CLI's exit and deferred-notice policy.
export
finishRun : RunOptions ->
  RunProgram ->
  Option (String, List Decl) ->
  List (String, String, List Diag) ->
  (String -> <IO> Unit) ->
  (List (String, String, List Diag) -> <IO> Unit) ->
  (Unit -> <IO> Unit) ->
  <IO> (Unit -> <IO, FFI "c"> Unit)
finishRun options program entry warnings abort abortJson postPerf =
  let target = options.target
  let jsonMode = options.jsonMode
  refuseMain target jsonMode entry abort abortJson
  let warningText =
    if jsonMode then
      ""
    else match flatMap renderTripleWarnings warnings
      [] => ""
      lines => "\{join "\n" lines}\n"
  if jsonMode then
    pendingRunDiags := filter ((_, _, diags) => not (isEmpty diags)) warnings
  else if warningText /= "" then
    ePutStr warningText
  currentEvalFile := target
  runJsonMode := jsonMode
  let execute = match options.engine
    EvalEngine =>
      _ =>
        options.confine ()
        putStr
          (reportingAtExit options (_ =>
            evalModulesOutputRunFacts
              program.facts
              program.core
              program.modules))
    VmEngine =>
      let reporting =
        if jsonMode && isNone options.saveProbe then
          Some (VmReportSpec target !pendingRunDiags (peekRunEnvelopeFields ()))
        else
          None
      let dispatch = match options.saveProbe
        Some save => save
        None =>
          vm =>
            options.keep warningText vm
            options.confine ()
            reportingAtExit options (_ =>
              runPreparedReporting reporting options.arguments vm)
      let prepared =
        prepareRunVm
          options.stdlibRoot
          options.link
          options.served
          program
          (isSome reporting)
      _ =>
        let result = andThen
          prepared
          (vm =>
            -- This one-shot invocation has finished checking and linking its modules.
            retainModuleInterfaces []
            clearLoadedSourceRecords ()
            dispatch vm)
        match result
          Ok () => ()
          Err reason =>
            if jsonMode then
              abortJson
                (!pendingRunDiags
                  ++ [
                    (
                      target,
                      readFileSafe target,
                      [mkDiag SevError EVmFailure ("VM: " ++ reason) None],
                    ),
                  ])
            else
              abort ("VM: " ++ reason)
  _ =>
    let _ = execute ()
    -- Timings must enter the sink before the final envelope drains it.
    let _ = postPerf ()
    -- Runtime aborts do not return; only clean execution reaches this flush.
    if jsonMode then flushRunEnvelope !pendingRunDiags
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "RunProgram" true) (mem "PreparedVm" false) (mem "runPreparedReporting" false) (mem "prepareRunVm" false) (mem "LinkVerdict" false) (mem "ServedStdlib" false))))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" true))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesOutputRunFacts" false) (mem "currentEvalFile" false) (mem "runJsonMode" false) (mem "pendingRunDiags" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "clearLoadedSourceRecords" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedFromReport" false) (mem "heldEntryMain" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfChecked" false) (mem "withSibling" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FrontOutput" true) (mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "flushRunEnvelope" false) (mem "peekRunEnvelopeFields" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "renderTripleWarnings" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainEntryError" false) (mem "ppMainEntryError" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageReport" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "SiblingPair" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "RunOptions" () ((variant "RunOptions" (ConNamed (field "engine" (TyCon "RunEngine")) (field "saveProbe" (TyApp (TyCon "Option") (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))) (field "keep" (TyFun (TyCon "String") (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyCon "Unit"))))) (field "confine" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))) (field "perfSince" (TyApp (TyCon "Option") (TyCon "Float"))) (field "stdlibRoot" (TyCon "String")) (field "arguments" (TyApp (TyCon "List") (TyCon "String"))) (field "target" (TyCon "String")) (field "jsonMode" (TyCon "Bool")) (field "link" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))) (field "served" (TyApp (TyCon "Option") (TyCon "ServedStdlib")))))) ())
(DExtern false "medakaRunStarts" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit")))))
(DExtern false "medakaRunEnded" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig false "reportingAtExit" (TyFun (TyCon "RunOptions") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyVar "a"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyVar "a")))))
(DFunDef false "reportingAtExit" ((PVar "options") (PVar "start")) (EBlock (DoExpr (EApp (EApp (EVar "medakaRunStarts") (EApp (EVar "stageReport") (ELit LUnit))) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1.0)))) (EFieldAccess (EVar "options") "perfSince")))) (DoLet false false (PVar "result") (EApp (EVar "start") (ELit LUnit))) (DoExpr (EApp (EVar "medakaRunEnded") (ELit LUnit))) (DoExpr (EVar "result"))))
(DTypeSig true "checkedRunProgram" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "EntryKey") (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "FrontOutput") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram"))))))))))
(DFunDef false "checkedRunProgram" ((PVar "paths") (PVar "runtime") (PVar "siblings") (PVar "driver") (PVar "held") (PVar "source") (PVar "front")) (EMatch (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "internal error: the typecheck published no checked program to run")))) (arm (PCon "Some" (PVar "checked")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "executedFromReport") (EFieldAccess (EVar "front") "foReport")) (EVar "driver")) (EVar "source"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "core") (PVar "modules")) () (EApp (EVar "Ok") (ERecordCreate "RunProgram" ((fa "paths" (EVar "paths")) (fa "outputs" (EFieldAccess (EVar "front") "foOutputs")) (fa "runtime" (EVar "runtime")) (fa "facts" (EApp (EApp (EVar "withSibling") (EVar "siblings")) (EApp (EApp (EVar "factsOfChecked") (EFieldAccess (EVar "front") "foOutputs")) (EVar "checked")))) (fa "core" (EVar "core")) (fa "modules" (EApp (EApp (EVar "heldEntryMain") (EApp (EVar "held") (EFieldAccess (EFieldAccess (EVar "front") "foOutputs") "doEffectDomains"))) (EVar "modules")))))))))))))
(DTypeSig true "refuseMain" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "refuseMain" ((PVar "target") (PVar "jsonMode") (PVar "entry") (PVar "abort") (PVar "abortJson")) (EMatch (EApp (EApp (EVar "andThen") (EVar "entry")) (ELam ((PTuple PWild (PVar "edecls"))) (EApp (EVar "mainEntryError") (EVar "edecls")))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "d")) () (EBlock (DoLet false false (PVar "tsrc") (EApp (EVar "readFileSafe") (EVar "target"))) (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "abortJson") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EVar "d"))))) (EApp (EVar "abort") (EApp (EApp (EApp (EVar "ppMainEntryError") (EVar "tsrc")) (EVar "target")) (EVar "d")))))))))
(DTypeSig true "finishRun" (TyFun (TyCon "RunOptions") (TyFun (TyCon "RunProgram") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))
(DFunDef false "finishRun" ((PVar "options") (PVar "program") (PVar "entry") (PVar "warnings") (PVar "abort") (PVar "abortJson") (PVar "postPerf")) (EBlock (DoLet false false (PVar "target") (EFieldAccess (EVar "options") "target")) (DoLet false false (PVar "jsonMode") (EFieldAccess (EVar "options") "jsonMode")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseMain") (EVar "target")) (EVar "jsonMode")) (EVar "entry")) (EVar "abort")) (EVar "abortJson"))) (DoLet false false (PVar "warningText") (EIf (EVar "jsonMode") (ELit (LString "")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "renderTripleWarnings")) (EVar "warnings")) (arm (PList) () (ELit (LString ""))) (arm (PVar "lines") () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines")))) (ELit (LString "\n"))))))) (DoExpr (EIf (EVar "jsonMode") (EApp (EApp (EVar "$setRef") (EVar "pendingRunDiags")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild PWild (PVar "diags"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "diags"))))) (EVar "warnings"))) (EIf (EBinOp "/=" (EVar "warningText") (ELit (LString ""))) (EApp (EVar "ePutStr") (EVar "warningText")) (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runJsonMode")) (EVar "jsonMode"))) (DoLet false false (PVar "execute") (EMatch (EFieldAccess (EVar "options") "engine") (arm (PCon "EvalEngine") () (ELam (PWild) (EBlock (DoExpr (EApp (EFieldAccess (EVar "options") "confine") (ELit LUnit))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EVar "reportingAtExit") (EVar "options")) (ELam (PWild) (EApp (EApp (EApp (EVar "evalModulesOutputRunFacts") (EFieldAccess (EVar "program") "facts")) (EFieldAccess (EVar "program") "core")) (EFieldAccess (EVar "program") "modules"))))))))) (arm (PCon "VmEngine") () (EBlock (DoLet false false (PVar "reporting") (EIf (EBinOp "&&" (EVar "jsonMode") (EApp (EVar "isNone") (EFieldAccess (EVar "options") "saveProbe"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VmReportSpec") (EVar "target")) (EUnOp "!" (EVar "pendingRunDiags"))) (EApp (EVar "peekRunEnvelopeFields") (ELit LUnit)))) (EVar "None"))) (DoLet false false (PVar "dispatch") (EMatch (EFieldAccess (EVar "options") "saveProbe") (arm (PCon "Some" (PVar "save")) () (EVar "save")) (arm (PCon "None") () (ELam ((PVar "vm")) (EBlock (DoExpr (EApp (EApp (EFieldAccess (EVar "options") "keep") (EVar "warningText")) (EVar "vm"))) (DoExpr (EApp (EFieldAccess (EVar "options") "confine") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "reportingAtExit") (EVar "options")) (ELam (PWild) (EApp (EApp (EApp (EVar "runPreparedReporting") (EVar "reporting")) (EFieldAccess (EVar "options") "arguments")) (EVar "vm")))))))))) (DoLet false false (PVar "prepared") (EApp (EApp (EApp (EApp (EApp (EVar "prepareRunVm") (EFieldAccess (EVar "options") "stdlibRoot")) (EFieldAccess (EVar "options") "link")) (EFieldAccess (EVar "options") "served")) (EVar "program")) (EApp (EVar "isSome") (EVar "reporting")))) (DoExpr (ELam (PWild) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "andThen") (EVar "prepared")) (ELam ((PVar "vm")) (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EListLit))) (DoExpr (EApp (EVar "clearLoadedSourceRecords") (ELit LUnit))) (DoExpr (EApp (EVar "dispatch") (EVar "vm"))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EIf (EVar "jsonMode") (EApp (EVar "abortJson") (EBinOp "++" (EUnOp "!" (EVar "pendingRunDiags")) (EListLit (ETuple (EVar "target") (EApp (EVar "readFileSafe") (EVar "target")) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EVmFailure")) (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))) (EVar "None"))))))) (EApp (EVar "abort") (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason")))))))))))))) (DoExpr (ELam (PWild) (EBlock (DoLet false false PWild (EApp (EVar "execute") (ELit LUnit))) (DoLet false false PWild (EApp (EVar "postPerf") (ELit LUnit))) (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags"))) (ELit LUnit))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "RunProgram" true) (mem "PreparedVm" false) (mem "runPreparedReporting" false) (mem "prepareRunVm" false) (mem "LinkVerdict" false) (mem "ServedStdlib" false))))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" true))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesOutputRunFacts" false) (mem "currentEvalFile" false) (mem "runJsonMode" false) (mem "pendingRunDiags" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "clearLoadedSourceRecords" false))))
(DUse false (UseGroup ("types" "module_interface") ((mem "retainModuleInterfaces" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedFromReport" false) (mem "heldEntryMain" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfChecked" false) (mem "withSibling" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FrontOutput" true) (mem "Diag" false) (mem "Severity" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "flushRunEnvelope" false) (mem "peekRunEnvelopeFields" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "renderTripleWarnings" false))))
(DUse false (UseGroup ("driver" "main_shape") ((mem "mainEntryError" false) (mem "ppMainEntryError" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageReport" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "SiblingPair" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "RunOptions" () ((variant "RunOptions" (ConNamed (field "engine" (TyCon "RunEngine")) (field "saveProbe" (TyApp (TyCon "Option") (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))) (field "keep" (TyFun (TyCon "String") (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyCon "Unit"))))) (field "confine" (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))) (field "perfSince" (TyApp (TyCon "Option") (TyCon "Float"))) (field "stdlibRoot" (TyCon "String")) (field "arguments" (TyApp (TyCon "List") (TyCon "String"))) (field "target" (TyCon "String")) (field "jsonMode" (TyCon "Bool")) (field "link" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))) (field "served" (TyApp (TyCon "Option") (TyCon "ServedStdlib")))))) ())
(DExtern false "medakaRunStarts" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit")))))
(DExtern false "medakaRunEnded" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig false "reportingAtExit" (TyFun (TyCon "RunOptions") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyVar "a"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyVar "a")))))
(DFunDef false "reportingAtExit" ((PVar "options") (PVar "start")) (EBlock (DoExpr (EApp (EApp (EVar "medakaRunStarts") (EApp (EVar "stageReport") (ELit LUnit))) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1.0)))) (EFieldAccess (EVar "options") "perfSince")))) (DoLet false false (PVar "result") (EApp (EVar "start") (ELit LUnit))) (DoExpr (EApp (EVar "medakaRunEnded") (ELit LUnit))) (DoExpr (EVar "result"))))
(DTypeSig true "checkedRunProgram" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "EntryKey") (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "FrontOutput") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram"))))))))))
(DFunDef false "checkedRunProgram" ((PVar "paths") (PVar "runtime") (PVar "siblings") (PVar "driver") (PVar "held") (PVar "source") (PVar "front")) (EMatch (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "internal error: the typecheck published no checked program to run")))) (arm (PCon "Some" (PVar "checked")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "executedFromReport") (EFieldAccess (EVar "front") "foReport")) (EVar "driver")) (EVar "source"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "core") (PVar "modules")) () (EApp (EVar "Ok") (ERecordCreate "RunProgram" ((fa "paths" (EVar "paths")) (fa "outputs" (EFieldAccess (EVar "front") "foOutputs")) (fa "runtime" (EVar "runtime")) (fa "facts" (EApp (EApp (EVar "withSibling") (EVar "siblings")) (EApp (EApp (EVar "factsOfChecked") (EFieldAccess (EVar "front") "foOutputs")) (EVar "checked")))) (fa "core" (EVar "core")) (fa "modules" (EApp (EApp (EVar "heldEntryMain") (EApp (EVar "held") (EFieldAccess (EFieldAccess (EVar "front") "foOutputs") "doEffectDomains"))) (EVar "modules")))))))))))))
(DTypeSig true "refuseMain" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "refuseMain" ((PVar "target") (PVar "jsonMode") (PVar "entry") (PVar "abort") (PVar "abortJson")) (EMatch (EApp (EApp (EMethodRef "andThen") (EVar "entry")) (ELam ((PTuple PWild (PVar "edecls"))) (EApp (EVar "mainEntryError") (EVar "edecls")))) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "d")) () (EBlock (DoLet false false (PVar "tsrc") (EApp (EVar "readFileSafe") (EVar "target"))) (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "abortJson") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EVar "d"))))) (EApp (EVar "abort") (EApp (EApp (EApp (EVar "ppMainEntryError") (EVar "tsrc")) (EVar "target")) (EVar "d")))))))))
(DTypeSig true "finishRun" (TyFun (TyCon "RunOptions") (TyFun (TyCon "RunProgram") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyFun (TyCon "Unit") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))
(DFunDef false "finishRun" ((PVar "options") (PVar "program") (PVar "entry") (PVar "warnings") (PVar "abort") (PVar "abortJson") (PVar "postPerf")) (EBlock (DoLet false false (PVar "target") (EFieldAccess (EVar "options") "target")) (DoLet false false (PVar "jsonMode") (EFieldAccess (EVar "options") "jsonMode")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseMain") (EVar "target")) (EVar "jsonMode")) (EVar "entry")) (EVar "abort")) (EVar "abortJson"))) (DoLet false false (PVar "warningText") (EIf (EVar "jsonMode") (ELit (LString "")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleWarnings")) (EVar "warnings")) (arm (PList) () (ELit (LString ""))) (arm (PVar "lines") () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines")))) (ELit (LString "\n"))))))) (DoExpr (EIf (EVar "jsonMode") (EApp (EApp (EVar "$setRef") (EVar "pendingRunDiags")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild PWild (PVar "diags"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "diags"))))) (EVar "warnings"))) (EIf (EBinOp "/=" (EVar "warningText") (ELit (LString ""))) (EApp (EVar "ePutStr") (EVar "warningText")) (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "runJsonMode")) (EVar "jsonMode"))) (DoLet false false (PVar "execute") (EMatch (EFieldAccess (EVar "options") "engine") (arm (PCon "EvalEngine") () (ELam (PWild) (EBlock (DoExpr (EApp (EFieldAccess (EVar "options") "confine") (ELit LUnit))) (DoExpr (EApp (EVar "putStr") (EApp (EApp (EVar "reportingAtExit") (EVar "options")) (ELam (PWild) (EApp (EApp (EApp (EVar "evalModulesOutputRunFacts") (EFieldAccess (EVar "program") "facts")) (EFieldAccess (EVar "program") "core")) (EFieldAccess (EVar "program") "modules"))))))))) (arm (PCon "VmEngine") () (EBlock (DoLet false false (PVar "reporting") (EIf (EBinOp "&&" (EVar "jsonMode") (EApp (EVar "isNone") (EFieldAccess (EVar "options") "saveProbe"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VmReportSpec") (EVar "target")) (EUnOp "!" (EVar "pendingRunDiags"))) (EApp (EVar "peekRunEnvelopeFields") (ELit LUnit)))) (EVar "None"))) (DoLet false false (PVar "dispatch") (EMatch (EFieldAccess (EVar "options") "saveProbe") (arm (PCon "Some" (PVar "save")) () (EVar "save")) (arm (PCon "None") () (ELam ((PVar "vm")) (EBlock (DoExpr (EApp (EApp (EFieldAccess (EVar "options") "keep") (EVar "warningText")) (EVar "vm"))) (DoExpr (EApp (EFieldAccess (EVar "options") "confine") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "reportingAtExit") (EVar "options")) (ELam (PWild) (EApp (EApp (EApp (EVar "runPreparedReporting") (EVar "reporting")) (EFieldAccess (EVar "options") "arguments")) (EVar "vm")))))))))) (DoLet false false (PVar "prepared") (EApp (EApp (EApp (EApp (EApp (EVar "prepareRunVm") (EFieldAccess (EVar "options") "stdlibRoot")) (EFieldAccess (EVar "options") "link")) (EFieldAccess (EVar "options") "served")) (EVar "program")) (EApp (EVar "isSome") (EVar "reporting")))) (DoExpr (ELam (PWild) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EMethodRef "andThen") (EVar "prepared")) (ELam ((PVar "vm")) (EBlock (DoExpr (EApp (EVar "retainModuleInterfaces") (EListLit))) (DoExpr (EApp (EVar "clearLoadedSourceRecords") (ELit LUnit))) (DoExpr (EApp (EVar "dispatch") (EVar "vm"))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EIf (EVar "jsonMode") (EApp (EVar "abortJson") (EBinOp "++" (EUnOp "!" (EVar "pendingRunDiags")) (EListLit (ETuple (EVar "target") (EApp (EVar "readFileSafe") (EVar "target")) (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EVmFailure")) (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))) (EVar "None"))))))) (EApp (EVar "abort") (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason")))))))))))))) (DoExpr (ELam (PWild) (EBlock (DoLet false false PWild (EApp (EVar "execute") (ELit LUnit))) (DoLet false false PWild (EApp (EVar "postPerf") (ELit LUnit))) (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags"))) (ELit LUnit))))))))
