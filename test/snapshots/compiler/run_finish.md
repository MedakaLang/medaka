# META
source_lines=183
stages=DESUGAR,MARK
# SOURCE
import tools.run_args.{RunEngine(..)}
import tools.vm_run.{
  RunProgram(..), runVmProgram, LinkVerdict(..), ServedStdlib(..), VmPath(..),
  vmPathFor, vmLinkVerdict
}
import tools.vm_report.{VmReportSpec(..)}
import eval.eval.{
  evalModulesOutputRunFacts, currentEvalFile, runJsonMode, pendingRunDiags
}
import driver.main_autoprint.{executedFromReport}
import types.capability_manifest.{EntryKey}
import types.program_facts.{factsOfChecked, withSibling}
import types.publish.{TcReport(..)}
import driver.diagnostics.{
  FrontOutput(..), Diag, Severity(..), readFileSafe, mainEntryError,
  ppMainEntryError, renderTripleWarnings, flushRunEnvelope,
  peekRunEnvelopeFields, mkDiag
}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Decl, SiblingPair}
import string.{join}

-- What the `run` verb was asked for: the engine, the stdlib root the loader read
-- the library modules from, the program's own arguments, the entry file and
-- whether `--json` was given; for the VM, the link verdict read before the drive
-- (`runLinkVerdict`) and the stdlib modules that drive served, if it did.
public export data RunOptions = RunOptions {
  engine : RunEngine,
  stdlibRoot : String,
  arguments : List String,
  target : String,
  jsonMode : Bool,
  link : Result String LinkVerdict,
  served : Option ServedStdlib,
}

-- How `run` drives the program: serving its stdlib modules from their
-- interface files, or checking every module.
public export data RunDrive =
  | ServeStdlib
  | ServeTrees
  | CheckAll
  deriving (Eq, Debug)

-- What `run`'s drive is chosen from, all of it known before the drive: the
-- engine, the VM's link verdict, whether `--json` was given, whether interface
-- files are read at all (`MEDAKA_NO_INTERFACE`) and whether the program loads a
-- stdlib module.
public export data DriveFacts = DriveFacts {
  dfEngine : RunEngine,
  dfLink : Result String LinkVerdict,
  dfJson : Bool,
  dfInterfaces : Bool,
  dfStdlibImport : Bool,
}

-- A linked VM lowers only the user modules. A plain evaluator run can
-- instead take the marked library trees from the files its loader verified.
export
runDriveFor : DriveFacts -> RunDrive
runDriveFor facts = match (facts.dfEngine, facts.dfLink)
  (VmEngine, Ok verdict) if facts.dfInterfaces
    && facts.dfStdlibImport
    && vmPathFor verdict.linkPolicy facts.dfJson verdict.linkApplicable
      == ViaPackage => ServeStdlib
  (EvalEngine, _) if facts.dfInterfaces
    && facts.dfStdlibImport
    && not facts.dfJson => ServeTrees
  _ => CheckAll

-- The VM's link verdict for the stdlib under [stdlibRoot]; the eval engine
-- reads no package, and never reads this.
export
runLinkVerdict : RunEngine ->
  String ->
  (Unit -> <IO> Option (List (String, String))) ->
  <IO, FileRead> Result String LinkVerdict
runLinkVerdict EvalEngine _ _ = Err "the eval engine links no package"
runLinkVerdict VmEngine root loaded = vmLinkVerdict root loaded

-- What the VM is told of a drive that served the stdlib: the drive's stamped
-- stdlib declarations [modules], and [fullDrive], a full drive of the same
-- program (`ServedStdlib`); None for a drive that checked every module.
export
servedFor : RunDrive ->
  List (String, List Decl) ->
  (Unit -> <IO> Result String RunProgram) ->
  Option ServedStdlib
servedFor ServeTrees _ _ = None
servedFor CheckAll _ _ = None
servedFor ServeStdlib modules fullDrive = Some ServedStdlib {
  stampedModules = modules,
  fullDrive = fullDrive,
}

-- A full redrive and a served drive both execute the trees and use the facts
-- from their own report.
export
checkedRunProgram : List (String, String) ->
  List Decl ->
  List SiblingPair ->
  EntryKey ->
  (List Decl, List (String, List Decl)) ->
  FrontOutput a ->
  Result String RunProgram
checkedRunProgram paths runtime siblings driver source front =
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
        modules = modules,
      }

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
  <IO> Unit
finishRun options program entry cohWarns abort abortJson postPerf =
  let target = options.target
  let jsonMode = options.jsonMode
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
  match options.engine
    EvalEngine =>
      putStr
        (evalModulesOutputRunFacts program.facts program.core program.modules)
    VmEngine =>
      match (runVmProgram
        options.stdlibRoot
        options.link
        options.served
        program
        (if jsonMode then
          Some (VmReportSpec target !pendingRunDiags (peekRunEnvelopeFields ()))
        else
          None)
        options.arguments)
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
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "RunProgram" true) (mem "runVmProgram" false) (mem "LinkVerdict" true) (mem "ServedStdlib" true) (mem "VmPath" true) (mem "vmPathFor" false) (mem "vmLinkVerdict" false))))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" true))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesOutputRunFacts" false) (mem "currentEvalFile" false) (mem "runJsonMode" false) (mem "pendingRunDiags" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedFromReport" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfChecked" false) (mem "withSibling" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FrontOutput" true) (mem "Diag" false) (mem "Severity" true) (mem "readFileSafe" false) (mem "mainEntryError" false) (mem "ppMainEntryError" false) (mem "renderTripleWarnings" false) (mem "flushRunEnvelope" false) (mem "peekRunEnvelopeFields" false) (mem "mkDiag" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "SiblingPair" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "RunOptions" () ((variant "RunOptions" (ConNamed (field "engine" (TyCon "RunEngine")) (field "stdlibRoot" (TyCon "String")) (field "arguments" (TyApp (TyCon "List") (TyCon "String"))) (field "target" (TyCon "String")) (field "jsonMode" (TyCon "Bool")) (field "link" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))) (field "served" (TyApp (TyCon "Option") (TyCon "ServedStdlib")))))) ())
(DData Public "RunDrive" () ((variant "ServeStdlib" (ConPos)) (variant "ServeTrees" (ConPos)) (variant "CheckAll" (ConPos))) ())
(DImpl true "Eq" ((TyCon "RunDrive")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ServeStdlib") (PCon "ServeStdlib")) () (EVar "True")) (arm (PTuple (PCon "ServeTrees") (PCon "ServeTrees")) () (EVar "True")) (arm (PTuple (PCon "CheckAll") (PCon "CheckAll")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "RunDrive")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ServeStdlib") () (ELit (LString "ServeStdlib"))) (arm (PCon "ServeTrees") () (ELit (LString "ServeTrees"))) (arm (PCon "CheckAll") () (ELit (LString "CheckAll")))))))
(DData Public "DriveFacts" () ((variant "DriveFacts" (ConNamed (field "dfEngine" (TyCon "RunEngine")) (field "dfLink" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))) (field "dfJson" (TyCon "Bool")) (field "dfInterfaces" (TyCon "Bool")) (field "dfStdlibImport" (TyCon "Bool"))))) ())
(DTypeSig true "runDriveFor" (TyFun (TyCon "DriveFacts") (TyCon "RunDrive")))
(DFunDef false "runDriveFor" ((PVar "facts")) (EMatch (ETuple (EFieldAccess (EVar "facts") "dfEngine") (EFieldAccess (EVar "facts") "dfLink")) (arm (PTuple (PCon "VmEngine") (PCon "Ok" (PVar "verdict"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "facts") "dfInterfaces") (EFieldAccess (EVar "facts") "dfStdlibImport")) (EBinOp "==" (EApp (EApp (EApp (EVar "vmPathFor") (EFieldAccess (EVar "verdict") "linkPolicy")) (EFieldAccess (EVar "facts") "dfJson")) (EFieldAccess (EVar "verdict") "linkApplicable")) (EVar "ViaPackage"))))) (EVar "ServeStdlib")) (arm (PTuple (PCon "EvalEngine") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "facts") "dfInterfaces") (EFieldAccess (EVar "facts") "dfStdlibImport")) (EApp (EVar "not") (EFieldAccess (EVar "facts") "dfJson"))))) (EVar "ServeTrees")) (arm PWild () (EVar "CheckAll"))))
(DTypeSig true "runLinkVerdict" (TyFun (TyCon "RunEngine") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict")))))))
(DFunDef false "runLinkVerdict" ((PCon "EvalEngine") PWild PWild) (EApp (EVar "Err") (ELit (LString "the eval engine links no package"))))
(DFunDef false "runLinkVerdict" ((PCon "VmEngine") (PVar "root") (PVar "loaded")) (EApp (EApp (EVar "vmLinkVerdict") (EVar "root")) (EVar "loaded")))
(DTypeSig true "servedFor" (TyFun (TyCon "RunDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram")))) (TyApp (TyCon "Option") (TyCon "ServedStdlib"))))))
(DFunDef false "servedFor" ((PCon "ServeTrees") PWild PWild) (EVar "None"))
(DFunDef false "servedFor" ((PCon "CheckAll") PWild PWild) (EVar "None"))
(DFunDef false "servedFor" ((PCon "ServeStdlib") (PVar "modules") (PVar "fullDrive")) (EApp (EVar "Some") (ERecordCreate "ServedStdlib" ((fa "stampedModules" (EVar "modules")) (fa "fullDrive" (EVar "fullDrive"))))))
(DTypeSig true "checkedRunProgram" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "EntryKey") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "FrontOutput") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram")))))))))
(DFunDef false "checkedRunProgram" ((PVar "paths") (PVar "runtime") (PVar "siblings") (PVar "driver") (PVar "source") (PVar "front")) (EMatch (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "internal error: the typecheck published no checked program to run")))) (arm (PCon "Some" (PVar "checked")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "executedFromReport") (EFieldAccess (EVar "front") "foReport")) (EVar "driver")) (EVar "source"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "core") (PVar "modules")) () (EApp (EVar "Ok") (ERecordCreate "RunProgram" ((fa "paths" (EVar "paths")) (fa "outputs" (EFieldAccess (EVar "front") "foOutputs")) (fa "runtime" (EVar "runtime")) (fa "facts" (EApp (EApp (EVar "withSibling") (EVar "siblings")) (EApp (EApp (EVar "factsOfChecked") (EFieldAccess (EVar "front") "foOutputs")) (EVar "checked")))) (fa "core" (EVar "core")) (fa "modules" (EVar "modules"))))))))))))
(DTypeSig true "finishRun" (TyFun (TyCon "RunOptions") (TyFun (TyCon "RunProgram") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "finishRun" ((PVar "options") (PVar "program") (PVar "entry") (PVar "cohWarns") (PVar "abort") (PVar "abortJson") (PVar "postPerf")) (EBlock (DoLet false false (PVar "target") (EFieldAccess (EVar "options") "target")) (DoLet false false (PVar "jsonMode") (EFieldAccess (EVar "options") "jsonMode")) (DoLet false false (PVar "tsrc") (EApp (EVar "readFileSafe") (EVar "target"))) (DoLet false false PWild (EMatch (EVar "entry") (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EMatch (EApp (EVar "mainEntryError") (EVar "edecls")) (arm (PCon "Some" (PVar "d")) () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "abortJson") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EVar "d")))))) (arm (PCon "False") () (EApp (EVar "abort") (EApp (EApp (EApp (EVar "ppMainEntryError") (EVar "tsrc")) (EVar "target")) (EVar "d")))))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false PWild (EIf (EVar "jsonMode") (EApp (EApp (EVar "setRef") (EVar "pendingRunDiags")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild PWild (PVar "diags"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "diags"))))) (EVar "cohWarns"))) (EMatch (EApp (EApp (EVar "flatMap") (EVar "renderTripleWarnings")) (EVar "cohWarns")) (arm (PList) () (ELit LUnit)) (arm (PVar "lines") () (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "runJsonMode")) (EVar "jsonMode"))) (DoExpr (EMatch (EFieldAccess (EVar "options") "engine") (arm (PCon "EvalEngine") () (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "evalModulesOutputRunFacts") (EFieldAccess (EVar "program") "facts")) (EFieldAccess (EVar "program") "core")) (EFieldAccess (EVar "program") "modules")))) (arm (PCon "VmEngine") () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runVmProgram") (EFieldAccess (EVar "options") "stdlibRoot")) (EFieldAccess (EVar "options") "link")) (EFieldAccess (EVar "options") "served")) (EVar "program")) (EIf (EVar "jsonMode") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VmReportSpec") (EVar "target")) (EUnOp "!" (EVar "pendingRunDiags"))) (EApp (EVar "peekRunEnvelopeFields") (ELit LUnit)))) (EVar "None"))) (EFieldAccess (EVar "options") "arguments")) (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EIf (EVar "jsonMode") (EApp (EVar "abortJson") (EBinOp "++" (EUnOp "!" (EVar "pendingRunDiags")) (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EVmFailure")) (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))) (EVar "None"))))))) (EApp (EVar "abort") (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))))))))) (DoLet false false PWild (EApp (EVar "postPerf") (ELit LUnit))) (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags"))) (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "RunProgram" true) (mem "runVmProgram" false) (mem "LinkVerdict" true) (mem "ServedStdlib" true) (mem "VmPath" true) (mem "vmPathFor" false) (mem "vmLinkVerdict" false))))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" true))))
(DUse false (UseGroup ("eval" "eval") ((mem "evalModulesOutputRunFacts" false) (mem "currentEvalFile" false) (mem "runJsonMode" false) (mem "pendingRunDiags" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "executedFromReport" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfChecked" false) (mem "withSibling" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FrontOutput" true) (mem "Diag" false) (mem "Severity" true) (mem "readFileSafe" false) (mem "mainEntryError" false) (mem "ppMainEntryError" false) (mem "renderTripleWarnings" false) (mem "flushRunEnvelope" false) (mem "peekRunEnvelopeFields" false) (mem "mkDiag" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "SiblingPair" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "RunOptions" () ((variant "RunOptions" (ConNamed (field "engine" (TyCon "RunEngine")) (field "stdlibRoot" (TyCon "String")) (field "arguments" (TyApp (TyCon "List") (TyCon "String"))) (field "target" (TyCon "String")) (field "jsonMode" (TyCon "Bool")) (field "link" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))) (field "served" (TyApp (TyCon "Option") (TyCon "ServedStdlib")))))) ())
(DData Public "RunDrive" () ((variant "ServeStdlib" (ConPos)) (variant "ServeTrees" (ConPos)) (variant "CheckAll" (ConPos))) ())
(DImpl true "Eq" ((TyCon "RunDrive")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ServeStdlib") (PCon "ServeStdlib")) () (EVar "True")) (arm (PTuple (PCon "ServeTrees") (PCon "ServeTrees")) () (EVar "True")) (arm (PTuple (PCon "CheckAll") (PCon "CheckAll")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "RunDrive")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ServeStdlib") () (ELit (LString "ServeStdlib"))) (arm (PCon "ServeTrees") () (ELit (LString "ServeTrees"))) (arm (PCon "CheckAll") () (ELit (LString "CheckAll")))))))
(DData Public "DriveFacts" () ((variant "DriveFacts" (ConNamed (field "dfEngine" (TyCon "RunEngine")) (field "dfLink" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))) (field "dfJson" (TyCon "Bool")) (field "dfInterfaces" (TyCon "Bool")) (field "dfStdlibImport" (TyCon "Bool"))))) ())
(DTypeSig true "runDriveFor" (TyFun (TyCon "DriveFacts") (TyCon "RunDrive")))
(DFunDef false "runDriveFor" ((PVar "facts")) (EMatch (ETuple (EFieldAccess (EVar "facts") "dfEngine") (EFieldAccess (EVar "facts") "dfLink")) (arm (PTuple (PCon "VmEngine") (PCon "Ok" (PVar "verdict"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "facts") "dfInterfaces") (EFieldAccess (EVar "facts") "dfStdlibImport")) (EBinOp "==" (EApp (EApp (EApp (EVar "vmPathFor") (EFieldAccess (EVar "verdict") "linkPolicy")) (EFieldAccess (EVar "facts") "dfJson")) (EFieldAccess (EVar "verdict") "linkApplicable")) (EVar "ViaPackage"))))) (EVar "ServeStdlib")) (arm (PTuple (PCon "EvalEngine") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "facts") "dfInterfaces") (EFieldAccess (EVar "facts") "dfStdlibImport")) (EApp (EVar "not") (EFieldAccess (EVar "facts") "dfJson"))))) (EVar "ServeTrees")) (arm PWild () (EVar "CheckAll"))))
(DTypeSig true "runLinkVerdict" (TyFun (TyCon "RunEngine") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict")))))))
(DFunDef false "runLinkVerdict" ((PCon "EvalEngine") PWild PWild) (EApp (EVar "Err") (ELit (LString "the eval engine links no package"))))
(DFunDef false "runLinkVerdict" ((PCon "VmEngine") (PVar "root") (PVar "loaded")) (EApp (EApp (EVar "vmLinkVerdict") (EVar "root")) (EVar "loaded")))
(DTypeSig true "servedFor" (TyFun (TyCon "RunDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram")))) (TyApp (TyCon "Option") (TyCon "ServedStdlib"))))))
(DFunDef false "servedFor" ((PCon "ServeTrees") PWild PWild) (EVar "None"))
(DFunDef false "servedFor" ((PCon "CheckAll") PWild PWild) (EVar "None"))
(DFunDef false "servedFor" ((PCon "ServeStdlib") (PVar "modules") (PVar "fullDrive")) (EApp (EVar "Some") (ERecordCreate "ServedStdlib" ((fa "stampedModules" (EVar "modules")) (fa "fullDrive" (EVar "fullDrive"))))))
(DTypeSig true "checkedRunProgram" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "EntryKey") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "FrontOutput") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram")))))))))
(DFunDef false "checkedRunProgram" ((PVar "paths") (PVar "runtime") (PVar "siblings") (PVar "driver") (PVar "source") (PVar "front")) (EMatch (EFieldAccess (EFieldAccess (EVar "front") "foReport") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "internal error: the typecheck published no checked program to run")))) (arm (PCon "Some" (PVar "checked")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "executedFromReport") (EFieldAccess (EVar "front") "foReport")) (EVar "driver")) (EVar "source"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "core") (PVar "modules")) () (EApp (EVar "Ok") (ERecordCreate "RunProgram" ((fa "paths" (EVar "paths")) (fa "outputs" (EFieldAccess (EVar "front") "foOutputs")) (fa "runtime" (EVar "runtime")) (fa "facts" (EApp (EApp (EVar "withSibling") (EVar "siblings")) (EApp (EApp (EVar "factsOfChecked") (EFieldAccess (EVar "front") "foOutputs")) (EVar "checked")))) (fa "core" (EVar "core")) (fa "modules" (EVar "modules"))))))))))))
(DTypeSig true "finishRun" (TyFun (TyCon "RunOptions") (TyFun (TyCon "RunProgram") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))) (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "finishRun" ((PVar "options") (PVar "program") (PVar "entry") (PVar "cohWarns") (PVar "abort") (PVar "abortJson") (PVar "postPerf")) (EBlock (DoLet false false (PVar "target") (EFieldAccess (EVar "options") "target")) (DoLet false false (PVar "jsonMode") (EFieldAccess (EVar "options") "jsonMode")) (DoLet false false (PVar "tsrc") (EApp (EVar "readFileSafe") (EVar "target"))) (DoLet false false PWild (EMatch (EVar "entry") (arm (PCon "Some" (PTuple PWild (PVar "edecls"))) () (EMatch (EApp (EVar "mainEntryError") (EVar "edecls")) (arm (PCon "Some" (PVar "d")) () (EMatch (EVar "jsonMode") (arm (PCon "True") () (EApp (EVar "abortJson") (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EVar "d")))))) (arm (PCon "False") () (EApp (EVar "abort") (EApp (EApp (EApp (EVar "ppMainEntryError") (EVar "tsrc")) (EVar "target")) (EVar "d")))))) (arm (PCon "None") () (ELit LUnit)))) (arm (PCon "None") () (ELit LUnit)))) (DoLet false false PWild (EIf (EVar "jsonMode") (EApp (EApp (EVar "setRef") (EVar "pendingRunDiags")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild PWild (PVar "diags"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "diags"))))) (EVar "cohWarns"))) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleWarnings")) (EVar "cohWarns")) (arm (PList) () (ELit LUnit)) (arm (PVar "lines") () (EApp (EVar "ePutStrLn") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "currentEvalFile")) (EVar "target"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "runJsonMode")) (EVar "jsonMode"))) (DoExpr (EMatch (EFieldAccess (EVar "options") "engine") (arm (PCon "EvalEngine") () (EApp (EVar "putStr") (EApp (EApp (EApp (EVar "evalModulesOutputRunFacts") (EFieldAccess (EVar "program") "facts")) (EFieldAccess (EVar "program") "core")) (EFieldAccess (EVar "program") "modules")))) (arm (PCon "VmEngine") () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runVmProgram") (EFieldAccess (EVar "options") "stdlibRoot")) (EFieldAccess (EVar "options") "link")) (EFieldAccess (EVar "options") "served")) (EVar "program")) (EIf (EVar "jsonMode") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VmReportSpec") (EVar "target")) (EUnOp "!" (EVar "pendingRunDiags"))) (EApp (EVar "peekRunEnvelopeFields") (ELit LUnit)))) (EVar "None"))) (EFieldAccess (EVar "options") "arguments")) (arm (PCon "Ok" (PLit LUnit)) () (ELit LUnit)) (arm (PCon "Err" (PVar "reason")) () (EIf (EVar "jsonMode") (EApp (EVar "abortJson") (EBinOp "++" (EUnOp "!" (EVar "pendingRunDiags")) (EListLit (ETuple (EVar "target") (EVar "tsrc") (EListLit (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "EVmFailure")) (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))) (EVar "None"))))))) (EApp (EVar "abort") (EBinOp "++" (ELit (LString "VM: ")) (EVar "reason"))))))))) (DoLet false false PWild (EApp (EVar "postPerf") (ELit LUnit))) (DoExpr (EIf (EVar "jsonMode") (EApp (EVar "flushRunEnvelope") (EUnOp "!" (EVar "pendingRunDiags"))) (ELit LUnit)))))
