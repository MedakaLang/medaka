# META
source_lines=127
stages=DESUGAR,MARK
# SOURCE
-- The run engine determines which parts of the checked program must come
-- from this drive. Only the linked VM can execute library code without trees.
import support.ordmap.{omEmpty, omKeys}
import tools.run_args.{RunEngine(..)}
import tools.vm_run.{
  RunProgram, LinkVerdict(..), ServedStdlib(..), VmPath(..), vmPathFor,
  vmLinkVerdict
}
import types.serve_policy.{ServedLibraries(..), noServedLibraries}
import driver.interface_files.{
  PreludeInputs, seedCheckedLibraries, seedStdlibTreeFiles
}
import driver.diagnostics.{FrontDriveIn(..), servingKeys, servingTreeKeys}
import driver.loader.{LoadedDecls}
import driver.main_autoprint.{
  asyncMainShapeError, executedMainInputs, valueMainCandidate
}
import frontend.ast.{Decl}
import frontend.resolve.{resolvedCore, resolvedModules}
import tools.check_policy.{EntryAnalysis, analyzeKeyedReport}
import types.tc_types.{DriveOutputs(..)}
import types.publish.{TcReport}
import types.capability_manifest.{EntryKey(..)}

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
    && not facts.dfJson
    && vmPathFor False verdict == ViaPackage => ServeStdlib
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

-- The libraries whose trees or facts this drive loaded from disk, and what their
-- facts files carry (nothing for trees).
export
seedRun : (String -> <IO> Unit) ->
  RunDrive ->
  PreludeInputs ->
  List String ->
  List LoadedDecls ->
  List (String, List Decl) ->
  <IO> ServedLibraries
seedRun stop ServeTrees prelude owned raw decls = ServedLibraries {
  slIds = omKeys (seedStdlibTreeFiles stop prelude owned raw decls),
  slDiags = omEmpty,
}
seedRun stop ServeStdlib prelude owned raw _ =
  seedCheckedLibraries stop prelude owned raw
seedRun _ CheckAll _ _ _ _ = noServedLibraries

export
elaborateRun : (String -> <IO> Unit) ->
  RunDrive ->
  List String ->
  FrontDriveIn ->
  EntryKey ->
  <IO> (EntryAnalysis, TcReport, DriveOutputs)
elaborateRun stop drive seeded d executionDriver =
  let resolved = d.fdResolved
  let modsD = resolvedModules resolved
  let (analysis, report, outputs) =
    analyzeKeyedReport
      (match drive
        ServeStdlib => servingKeys d
        ServeTrees => servingTreeKeys seeded d
        CheckAll => None)
      (executedMainInputs d.fdInputs executionDriver modsD)
      (valueMainCandidate (resolvedCore resolved) modsD)
      (Some executionDriver.binding)
      resolved
  -- A program with errors is refused with its diagnostics, the shape of an
  -- `Async` main among them.
  let _ = match asyncMainShapeError outputs.doEntryOutcome modsD
    Some msg if isSome report.trChecked => stop msg
    _ => ()
  (analysis, report, outputs)
# DESUGAR
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "RunProgram" false) (mem "LinkVerdict" true) (mem "ServedStdlib" true) (mem "VmPath" true) (mem "vmPathFor" false) (mem "vmLinkVerdict" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true) (mem "noServedLibraries" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false) (mem "seedCheckedLibraries" false) (mem "seedStdlibTreeFiles" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FrontDriveIn" true) (mem "servingKeys" false) (mem "servingTreeKeys" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadedDecls" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "asyncMainShapeError" false) (mem "executedMainInputs" false) (mem "valueMainCandidate" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolvedCore" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "EntryAnalysis" false) (mem "analyzeKeyedReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DData Public "RunDrive" () ((variant "ServeStdlib" (ConPos)) (variant "ServeTrees" (ConPos)) (variant "CheckAll" (ConPos))) ())
(DImpl true "Eq" ((TyCon "RunDrive")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ServeStdlib") (PCon "ServeStdlib")) () (EVar "True")) (arm (PTuple (PCon "ServeTrees") (PCon "ServeTrees")) () (EVar "True")) (arm (PTuple (PCon "CheckAll") (PCon "CheckAll")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "RunDrive")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ServeStdlib") () (ELit (LString "ServeStdlib"))) (arm (PCon "ServeTrees") () (ELit (LString "ServeTrees"))) (arm (PCon "CheckAll") () (ELit (LString "CheckAll")))))))
(DData Public "DriveFacts" () ((variant "DriveFacts" (ConNamed (field "dfEngine" (TyCon "RunEngine")) (field "dfLink" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))) (field "dfJson" (TyCon "Bool")) (field "dfInterfaces" (TyCon "Bool")) (field "dfStdlibImport" (TyCon "Bool"))))) ())
(DTypeSig true "runDriveFor" (TyFun (TyCon "DriveFacts") (TyCon "RunDrive")))
(DFunDef false "runDriveFor" ((PVar "facts")) (EMatch (ETuple (EFieldAccess (EVar "facts") "dfEngine") (EFieldAccess (EVar "facts") "dfLink")) (arm (PTuple (PCon "VmEngine") (PCon "Ok" (PVar "verdict"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "facts") "dfInterfaces") (EFieldAccess (EVar "facts") "dfStdlibImport")) (EApp (EVar "not") (EFieldAccess (EVar "facts") "dfJson"))) (EBinOp "==" (EApp (EApp (EVar "vmPathFor") (EVar "False")) (EVar "verdict")) (EVar "ViaPackage"))))) (EVar "ServeStdlib")) (arm (PTuple (PCon "EvalEngine") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "facts") "dfInterfaces") (EFieldAccess (EVar "facts") "dfStdlibImport")) (EApp (EVar "not") (EFieldAccess (EVar "facts") "dfJson"))))) (EVar "ServeTrees")) (arm PWild () (EVar "CheckAll"))))
(DTypeSig true "runLinkVerdict" (TyFun (TyCon "RunEngine") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict")))))))
(DFunDef false "runLinkVerdict" ((PCon "EvalEngine") PWild PWild) (EApp (EVar "Err") (ELit (LString "the eval engine links no package"))))
(DFunDef false "runLinkVerdict" ((PCon "VmEngine") (PVar "root") (PVar "loaded")) (EApp (EApp (EVar "vmLinkVerdict") (EVar "root")) (EVar "loaded")))
(DTypeSig true "servedFor" (TyFun (TyCon "RunDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram")))) (TyApp (TyCon "Option") (TyCon "ServedStdlib"))))))
(DFunDef false "servedFor" ((PCon "ServeTrees") PWild PWild) (EVar "None"))
(DFunDef false "servedFor" ((PCon "CheckAll") PWild PWild) (EVar "None"))
(DFunDef false "servedFor" ((PCon "ServeStdlib") (PVar "modules") (PVar "fullDrive")) (EApp (EVar "Some") (ERecordCreate "ServedStdlib" ((fa "stampedModules" (EVar "modules")) (fa "fullDrive" (EVar "fullDrive"))))))
(DTypeSig true "seedRun" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "RunDrive") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "ServedLibraries")))))))))
(DFunDef false "seedRun" ((PVar "stop") (PCon "ServeTrees") (PVar "prelude") (PVar "owned") (PVar "raw") (PVar "decls")) (ERecordCreate "ServedLibraries" ((fa "slIds" (EApp (EVar "omKeys") (EApp (EApp (EApp (EApp (EApp (EVar "seedStdlibTreeFiles") (EVar "stop")) (EVar "prelude")) (EVar "owned")) (EVar "raw")) (EVar "decls")))) (fa "slDiags" (EVar "omEmpty")))))
(DFunDef false "seedRun" ((PVar "stop") (PCon "ServeStdlib") (PVar "prelude") (PVar "owned") (PVar "raw") PWild) (EApp (EApp (EApp (EApp (EVar "seedCheckedLibraries") (EVar "stop")) (EVar "prelude")) (EVar "owned")) (EVar "raw")))
(DFunDef false "seedRun" (PWild (PCon "CheckAll") PWild PWild PWild PWild) (EVar "noServedLibraries"))
(DTypeSig true "elaborateRun" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "RunDrive") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FrontDriveIn") (TyFun (TyCon "EntryKey") (TyEffect ("IO") None (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs")))))))))
(DFunDef false "elaborateRun" ((PVar "stop") (PVar "drive") (PVar "seeded") (PVar "d") (PVar "executionDriver")) (EBlock (DoLet false false (PVar "resolved") (EFieldAccess (EVar "d") "fdResolved")) (DoLet false false (PVar "modsD") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PTuple (PVar "analysis") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeKeyedReport") (EMatch (EVar "drive") (arm (PCon "ServeStdlib") () (EApp (EVar "servingKeys") (EVar "d"))) (arm (PCon "ServeTrees") () (EApp (EApp (EVar "servingTreeKeys") (EVar "seeded")) (EVar "d"))) (arm (PCon "CheckAll") () (EVar "None")))) (EApp (EApp (EApp (EVar "executedMainInputs") (EFieldAccess (EVar "d") "fdInputs")) (EVar "executionDriver")) (EVar "modsD"))) (EApp (EApp (EVar "valueMainCandidate") (EApp (EVar "resolvedCore") (EVar "resolved"))) (EVar "modsD"))) (EApp (EVar "Some") (EFieldAccess (EVar "executionDriver") "binding"))) (EVar "resolved"))) (DoLet false false PWild (EMatch (EApp (EApp (EVar "asyncMainShapeError") (EFieldAccess (EVar "outputs") "doEntryOutcome")) (EVar "modsD")) (arm (PCon "Some" (PVar "msg")) ((GBool (EApp (EVar "isSome") (EFieldAccess (EVar "report") "trChecked")))) (EApp (EVar "stop") (EVar "msg"))) (arm PWild () (ELit LUnit)))) (DoExpr (ETuple (EVar "analysis") (EVar "report") (EVar "outputs")))))
# MARK
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("tools" "run_args") ((mem "RunEngine" true))))
(DUse false (UseGroup ("tools" "vm_run") ((mem "RunProgram" false) (mem "LinkVerdict" true) (mem "ServedStdlib" true) (mem "VmPath" true) (mem "vmPathFor" false) (mem "vmLinkVerdict" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" true) (mem "noServedLibraries" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false) (mem "seedCheckedLibraries" false) (mem "seedStdlibTreeFiles" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FrontDriveIn" true) (mem "servingKeys" false) (mem "servingTreeKeys" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadedDecls" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "asyncMainShapeError" false) (mem "executedMainInputs" false) (mem "valueMainCandidate" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolvedCore" false) (mem "resolvedModules" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "EntryAnalysis" false) (mem "analyzeKeyedReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("types" "publish") ((mem "TcReport" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DData Public "RunDrive" () ((variant "ServeStdlib" (ConPos)) (variant "ServeTrees" (ConPos)) (variant "CheckAll" (ConPos))) ())
(DImpl true "Eq" ((TyCon "RunDrive")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ServeStdlib") (PCon "ServeStdlib")) () (EVar "True")) (arm (PTuple (PCon "ServeTrees") (PCon "ServeTrees")) () (EVar "True")) (arm (PTuple (PCon "CheckAll") (PCon "CheckAll")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "RunDrive")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ServeStdlib") () (ELit (LString "ServeStdlib"))) (arm (PCon "ServeTrees") () (ELit (LString "ServeTrees"))) (arm (PCon "CheckAll") () (ELit (LString "CheckAll")))))))
(DData Public "DriveFacts" () ((variant "DriveFacts" (ConNamed (field "dfEngine" (TyCon "RunEngine")) (field "dfLink" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))) (field "dfJson" (TyCon "Bool")) (field "dfInterfaces" (TyCon "Bool")) (field "dfStdlibImport" (TyCon "Bool"))))) ())
(DTypeSig true "runDriveFor" (TyFun (TyCon "DriveFacts") (TyCon "RunDrive")))
(DFunDef false "runDriveFor" ((PVar "facts")) (EMatch (ETuple (EFieldAccess (EVar "facts") "dfEngine") (EFieldAccess (EVar "facts") "dfLink")) (arm (PTuple (PCon "VmEngine") (PCon "Ok" (PVar "verdict"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "facts") "dfInterfaces") (EFieldAccess (EVar "facts") "dfStdlibImport")) (EApp (EVar "not") (EFieldAccess (EVar "facts") "dfJson"))) (EBinOp "==" (EApp (EApp (EVar "vmPathFor") (EVar "False")) (EVar "verdict")) (EVar "ViaPackage"))))) (EVar "ServeStdlib")) (arm (PTuple (PCon "EvalEngine") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "facts") "dfInterfaces") (EFieldAccess (EVar "facts") "dfStdlibImport")) (EApp (EVar "not") (EFieldAccess (EVar "facts") "dfJson"))))) (EVar "ServeTrees")) (arm PWild () (EVar "CheckAll"))))
(DTypeSig true "runLinkVerdict" (TyFun (TyCon "RunEngine") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict")))))))
(DFunDef false "runLinkVerdict" ((PCon "EvalEngine") PWild PWild) (EApp (EVar "Err") (ELit (LString "the eval engine links no package"))))
(DFunDef false "runLinkVerdict" ((PCon "VmEngine") (PVar "root") (PVar "loaded")) (EApp (EApp (EVar "vmLinkVerdict") (EVar "root")) (EVar "loaded")))
(DTypeSig true "servedFor" (TyFun (TyCon "RunDrive") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram")))) (TyApp (TyCon "Option") (TyCon "ServedStdlib"))))))
(DFunDef false "servedFor" ((PCon "ServeTrees") PWild PWild) (EVar "None"))
(DFunDef false "servedFor" ((PCon "CheckAll") PWild PWild) (EVar "None"))
(DFunDef false "servedFor" ((PCon "ServeStdlib") (PVar "modules") (PVar "fullDrive")) (EApp (EVar "Some") (ERecordCreate "ServedStdlib" ((fa "stampedModules" (EVar "modules")) (fa "fullDrive" (EVar "fullDrive"))))))
(DTypeSig true "seedRun" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "RunDrive") (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "ServedLibraries")))))))))
(DFunDef false "seedRun" ((PVar "stop") (PCon "ServeTrees") (PVar "prelude") (PVar "owned") (PVar "raw") (PVar "decls")) (ERecordCreate "ServedLibraries" ((fa "slIds" (EApp (EVar "omKeys") (EApp (EApp (EApp (EApp (EApp (EVar "seedStdlibTreeFiles") (EVar "stop")) (EVar "prelude")) (EVar "owned")) (EVar "raw")) (EVar "decls")))) (fa "slDiags" (EVar "omEmpty")))))
(DFunDef false "seedRun" ((PVar "stop") (PCon "ServeStdlib") (PVar "prelude") (PVar "owned") (PVar "raw") PWild) (EApp (EApp (EApp (EApp (EVar "seedCheckedLibraries") (EVar "stop")) (EVar "prelude")) (EVar "owned")) (EVar "raw")))
(DFunDef false "seedRun" (PWild (PCon "CheckAll") PWild PWild PWild PWild) (EVar "noServedLibraries"))
(DTypeSig true "elaborateRun" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "RunDrive") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FrontDriveIn") (TyFun (TyCon "EntryKey") (TyEffect ("IO") None (TyTuple (TyCon "EntryAnalysis") (TyCon "TcReport") (TyCon "DriveOutputs")))))))))
(DFunDef false "elaborateRun" ((PVar "stop") (PVar "drive") (PVar "seeded") (PVar "d") (PVar "executionDriver")) (EBlock (DoLet false false (PVar "resolved") (EFieldAccess (EVar "d") "fdResolved")) (DoLet false false (PVar "modsD") (EApp (EVar "resolvedModules") (EVar "resolved"))) (DoLet false false (PTuple (PVar "analysis") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EApp (EVar "analyzeKeyedReport") (EMatch (EVar "drive") (arm (PCon "ServeStdlib") () (EApp (EVar "servingKeys") (EVar "d"))) (arm (PCon "ServeTrees") () (EApp (EApp (EVar "servingTreeKeys") (EVar "seeded")) (EVar "d"))) (arm (PCon "CheckAll") () (EVar "None")))) (EApp (EApp (EApp (EVar "executedMainInputs") (EFieldAccess (EVar "d") "fdInputs")) (EVar "executionDriver")) (EVar "modsD"))) (EApp (EApp (EVar "valueMainCandidate") (EApp (EVar "resolvedCore") (EVar "resolved"))) (EVar "modsD"))) (EApp (EVar "Some") (EFieldAccess (EVar "executionDriver") "binding"))) (EVar "resolved"))) (DoLet false false PWild (EMatch (EApp (EApp (EVar "asyncMainShapeError") (EFieldAccess (EVar "outputs") "doEntryOutcome")) (EVar "modsD")) (arm (PCon "Some" (PVar "msg")) ((GBool (EApp (EVar "isSome") (EFieldAccess (EVar "report") "trChecked")))) (EApp (EVar "stop") (EVar "msg"))) (arm PWild () (ELit LUnit)))) (DoExpr (ETuple (EVar "analysis") (EVar "report") (EVar "outputs")))))
