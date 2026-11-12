# META
source_lines=194
stages=DESUGAR,MARK
# SOURCE
import frontend.source_sites.{stampModulePaths}
import backend.native_call_plan.{nativeCalls, NativeCall}
import map as M
import driver.main_autoprint.{
  mainEntryKey, executedMainRequirement, factsForExecutedTrees
}
import types.typecheck.{checkedFfiExternTypeNamesModules}
import types.tc_types.{DriveOutputs}
import types.program_facts.{withCheckedExternSources}
import types.capability_manifest.{EntryKey(..)}
import backend.bc_emit.{emitProgramObject}
import backend.bc_object.{
  BytecodeObject, FunctionCode, Reference(..), encodeObject
}
import backend.emit_plan.{buildEmitPlan}
import backend.emit_target.{Backend(..)}
import backend.dispatch_reach.{reachClosedProgram}
import backend.extern_catalog.{runtimeDomain}
import frontend.ast.{Decl, externDecls}
import types.program_facts.{ProgramFacts(..), withSymbolOrigins}
import types.private_mangle.{mangleUnitsEvFor}
import types.capability_manifest.{ManifestRequirement}
import ir.core_ir_lower.{lowerProgramEmitChecked, wholeProgramConfig}
import ir.core_pass.{PassConfig}
import ir.core_ir.{
  CProgram(..), CBind(..), DeclFacts, originModule, isModuleMain
}
import ir.dce.{dceFilter, valueRoots}
import bytes as B
import tools.vm_report.{VmReportSpec, prepareVmReport}

export
entryIndex : String -> DeclFacts -> List FunctionCode -> Result String Int
entryIndex owner facts functions = go 0 functions None
  where
    go _ [] None = Err "VM object has no main entry"
    go _ [] (Some index) = Ok index
    go index (entry :: rest) found =
      let name = (entry : FunctionCode).name
      if isModuleMain facts name
        && originModule facts name == owner then match found
        Some _ => Err "VM object has ambiguous main origins"
        None => go (index + 1) rest (Some index)
      else
        go (index + 1) rest found

export
compilePreparedVm : ManifestRequirement ->
  String ->
  List Decl ->
  ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  Result String (BytecodeObject, Int)
compilePreparedVm requirement owner runtime facts core modules = do
  let program = lowerPreparedVm wholeProgramConfig owner facts core modules
  let domain = runtimeDomain (externDecls runtime)
  object <- mapErr
    display
    (emitProgramObject
      requirement
      owner
      program
      (buildEmitPlan VmBackend domain program))
  let (CProgram _ _ _ _ _ declared) = program
  entry <- entryIndex owner declared object.functions
  Ok (object, entry)

-- The single lowered, reachability-closed program of the entry module `owner`:
-- the whole-program Core that bytecode is emitted from, and that a split build
-- partitions between its native and bytecode halves. A whole-program caller
-- passes `wholeProgramConfig`; a split build passes a config with the
-- whole-program passes off, because its native half serves modules the
-- program's own code does not exhaust.
export
lowerPreparedVm : PassConfig ->
  String ->
  ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  CProgram
lowerPreparedVm config owner facts core modules =
  let (coreD, modulesD, origins) = mangleUnitsEvFor facts.pfSibling core modules
  let loweredFacts = withSymbolOrigins origins facts
  let declarations = coreD ++ flatMap snd modulesD
  let unreached =
    lowerProgramEmitChecked config loweredFacts [] (dceFilter declarations)
  let (CProgram bindings _ _ _ _ sourceFacts) = unreached
  let entries =
    flatMap
      ((CBind name _ _ _) =>
        if isModuleMain sourceFacts name
          && originModule sourceFacts name == owner then
          [name]
        else
          [])
      bindings
  let initializers =
    filter
      (name => not (isModuleMain sourceFacts name))
      (valueRoots declarations)
  reachClosedProgram (entries ++ initializers) unreached

export
runScalarObject : (BytecodeObject, Int, Int) -> <IO> Result String String
runScalarObject = runScalarWithArgs []

runScalarWithArgs : List String ->
  (BytecodeObject, Int, Int) ->
  <IO> Result String String
runScalarWithArgs arguments (object, entry, kind) = do
  bytes <- runtimeObjectBytes object
  program <- vmLoadObject (B.lendByteBlockUnsafe bytes) arguments
  vmRunScalar program entry kind

runtimeObjectBytes : BytecodeObject -> Result String B.Bytes
runtimeObjectBytes object = do
  available <- mapErr display nativeCalls
  let names = M.fromList (map ((call : NativeCall) => (call.key, ())) available)
  _ <- checkRuntimeExterns names object.references
  mapErr display (encodeObject object)

export data PreparedVm = PreparedVm {
  object : BytecodeObject,
  entry : Int,
  bytes : B.Bytes,
}

export
prepareExecutedVm : List (String, String) ->
  DriveOutputs ->
  List Decl ->
  ProgramFacts ->
  (List Decl, List (String, List Decl)) ->
  Result String PreparedVm
prepareExecutedVm paths outputs runtime facts (core, unstamped) = do
  let modules = stampModulePaths paths unstamped
  let externFacts =
    withCheckedExternSources
      checkedFfiExternTypeNamesModules
      outputs
      core
      modules
      facts
  let (EntryKey owner _) = mainEntryKey modules
  (object, entry) <- compilePreparedVm
    (executedMainRequirement modules)
    owner
    runtime
    (factsForExecutedTrees externFacts modules)
    core
    modules
  bytes <- runtimeObjectBytes object
  Ok (PreparedVm object entry bytes)

export
runPreparedVm : List String -> PreparedVm -> <IO> Result String Unit
runPreparedVm arguments prepared = do
  program <- vmLoadObject (B.lendByteBlockUnsafe prepared.bytes) arguments
  _ <- vmRunScalar program prepared.entry 11
  Ok ()

export
runExecutedVm : List (String, String) ->
  Option VmReportSpec ->
  List String ->
  DriveOutputs ->
  List Decl ->
  ProgramFacts ->
  (List Decl, List (String, List Decl)) ->
  <IO> Result String Unit
runExecutedVm paths reporting arguments outputs runtime facts trees = do
  prepared <- prepareExecutedVm paths outputs runtime facts trees
  match reporting
    None => runPreparedVm arguments prepared
    Some spec =>
      let report = prepareVmReport spec prepared.object.sites
      vmExecuteReported
        (B.lendByteBlockUnsafe prepared.bytes)
        arguments
        prepared.entry
        report.entries
        report.fallback
        report.envelope
        report.clean

checkRuntimeExterns : M.Map String Unit -> List Reference -> Result String Unit
checkRuntimeExterns _ [] = Ok ()
checkRuntimeExterns names ((RuntimeExtern name) :: rest) =
  if M.has name names then
    checkRuntimeExterns names rest
  else
    Err ("unsupported runtime extern: " ++ name)
checkRuntimeExterns names (_ :: rest) = checkRuntimeExterns names rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "source_sites") ((mem "stampModulePaths" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "nativeCalls" false) (mem "NativeCall" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "mainEntryKey" false) (mem "executedMainRequirement" false) (mem "factsForExecutedTrees" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkedFfiExternTypeNamesModules" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "withCheckedExternSources" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DUse false (UseGroup ("backend" "bc_emit") ((mem "emitProgramObject" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachClosedProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "externDecls" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "wholeProgramConfig" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "DeclFacts" false) (mem "originModule" false) (mem "isModuleMain" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" false) (mem "prepareVmReport" false))))
(DTypeSig true "entryIndex" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "FunctionCode")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "entryIndex" ((PVar "owner") (PVar "facts") (PVar "functions")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PCon "None")) (EApp (EVar "Err") (ELit (LString "VM object has no main entry")))) (clause (PWild (PList) (PCon "Some" (PVar "index"))) (EApp (EVar "Ok") (EVar "index"))) (clause ((PVar "index") (PCons (PVar "entry") (PVar "rest")) (PVar "found")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "owner"))) (EMatch (EVar "found") (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "VM object has ambiguous main origins")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "Some") (EVar "index"))))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")) (EVar "found")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "functions")) (EVar "None"))))
(DTypeSig true "compilePreparedVm" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int"))))))))))
(DFunDef false "compilePreparedVm" ((PVar "requirement") (PVar "owner") (PVar "runtime") (PVar "facts") (PVar "core") (PVar "modules")) (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (EVar "wholeProgramConfig")) (EVar "owner")) (EVar "facts")) (EVar "core")) (EVar "modules")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EApp (EVar "emitProgramObject") (EVar "requirement")) (EVar "owner")) (EVar "program")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "VmBackend")) (EVar "domain")) (EVar "program"))))) (ELam ((PVar "object")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry")))))))))))
(DTypeSig true "lowerPreparedVm" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "CProgram")))))))
(DFunDef false "lowerPreparedVm" ((PVar "config") (PVar "owner") (PVar "facts") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "coreD") (PVar "modulesD") (PVar "origins")) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "core")) (EVar "modules"))) (DoLet false false (PVar "loweredFacts") (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EVar "facts"))) (DoLet false false (PVar "declarations") (EBinOp "++" (EVar "coreD") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesD")))) (DoLet false false (PVar "unreached") (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "loweredFacts")) (EListLit)) (EApp (EVar "dceFilter") (EVar "declarations")))) (DoLet false false (PCon "CProgram" (PVar "bindings") PWild PWild PWild PWild (PVar "sourceFacts")) (EVar "unreached")) (DoLet false false (PVar "entries") (EApp (EApp (EVar "flatMap") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "sourceFacts")) (EVar "name")) (EVar "owner"))) (EListLit (EVar "name")) (EListLit)))) (EVar "bindings"))) (DoLet false false (PVar "initializers") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name"))))) (EApp (EVar "valueRoots") (EVar "declarations")))) (DoExpr (EApp (EApp (EVar "reachClosedProgram") (EBinOp "++" (EVar "entries") (EVar "initializers"))) (EVar "unreached")))))
(DTypeSig true "runScalarObject" (TyFun (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runScalarObject" () (EApp (EVar "runScalarWithArgs") (EListLit)))
(DTypeSig false "runScalarWithArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "runScalarWithArgs" ((PVar "arguments") (PTuple (PVar "object") (PVar "entry") (PVar "kind"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EVar "entry")) (EVar "kind")))))))
(DTypeSig false "runtimeObjectBytes" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "B.Bytes"))))
(DFunDef false "runtimeObjectBytes" ((PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EVar "nativeCalls"))) (ELam ((PVar "available")) (ELet false (PVar "names") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "call")) (ELet false PWild (EAnnot (EVar "call") (TyCon "NativeCall")) (ETuple (EFieldAccess (EVar "call") "key") (ELit LUnit))))) (EVar "available"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "encodeObject") (EVar "object")))))))))
(DData Abstract "PreparedVm" () ((variant "PreparedVm" (ConNamed (field "object" (TyCon "BytecodeObject")) (field "entry" (TyCon "Int")) (field "bytes" (TyCon "B.Bytes"))))) ())
(DTypeSig true "prepareExecutedVm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm"))))))))
(DFunDef false "prepareExecutedVm" ((PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (ELet false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped")) (ELet false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts")) (ELet false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compilePreparedVm") (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "runtime")) (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules"))) (EVar "core")) (EVar "modules"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")))))))))))))
(DTypeSig true "runPreparedVm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "runPreparedVm" ((PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EFieldAccess (EVar "prepared") "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "runExecutedVm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "runExecutedVm" ((PVar "paths") (PVar "reporting") (PVar "arguments") (PVar "outputs") (PVar "runtime") (PVar "facts") (PVar "trees")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "prepareExecutedVm") (EVar "paths")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "trees"))) (ELam ((PVar "prepared")) (EMatch (EVar "reporting") (arm (PCon "None") () (EApp (EApp (EVar "runPreparedVm") (EVar "arguments")) (EVar "prepared"))) (arm (PCon "Some" (PVar "spec")) () (EBlock (DoLet false false (PVar "report") (EApp (EApp (EVar "prepareVmReport") (EVar "spec")) (EFieldAccess (EFieldAccess (EVar "prepared") "object") "sites"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "vmExecuteReported") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments")) (EFieldAccess (EVar "prepared") "entry")) (EFieldAccess (EVar "report") "entries")) (EFieldAccess (EVar "report") "fallback")) (EFieldAccess (EVar "report") "envelope")) (EFieldAccess (EVar "report") "clean")))))))))
(DTypeSig false "checkRuntimeExterns" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Reference")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkRuntimeExterns" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkRuntimeExterns" ((PVar "names") (PCons (PCon "RuntimeExtern" (PVar "name")) (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")) (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EVar "rest")) (EApp (EVar "Err") (EBinOp "++" (ELit (LString "unsupported runtime extern: ")) (EVar "name")))))
(DFunDef false "checkRuntimeExterns" ((PVar "names") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EVar "rest")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "source_sites") ((mem "stampModulePaths" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "nativeCalls" false) (mem "NativeCall" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "mainEntryKey" false) (mem "executedMainRequirement" false) (mem "factsForExecutedTrees" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkedFfiExternTypeNamesModules" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "withCheckedExternSources" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DUse false (UseGroup ("backend" "bc_emit") ((mem "emitProgramObject" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachClosedProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "externDecls" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "wholeProgramConfig" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "DeclFacts" false) (mem "originModule" false) (mem "isModuleMain" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" false) (mem "prepareVmReport" false))))
(DTypeSig true "entryIndex" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "FunctionCode")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "entryIndex" ((PVar "owner") (PVar "facts") (PVar "functions")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PCon "None")) (EApp (EVar "Err") (ELit (LString "VM object has no main entry")))) (clause (PWild (PList) (PCon "Some" (PVar "index"))) (EApp (EVar "Ok") (EMethodRef "index"))) (clause ((PVar "index") (PCons (PVar "entry") (PVar "rest")) (PVar "found")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "owner"))) (EMatch (EVar "found") (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "VM object has ambiguous main origins")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "Some") (EMethodRef "index"))))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")) (EVar "found")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "functions")) (EVar "None"))))
(DTypeSig true "compilePreparedVm" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int"))))))))))
(DFunDef false "compilePreparedVm" ((PVar "requirement") (PVar "owner") (PVar "runtime") (PVar "facts") (PVar "core") (PVar "modules")) (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (EVar "wholeProgramConfig")) (EVar "owner")) (EVar "facts")) (EVar "core")) (EVar "modules")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EVar "emitProgramObject") (EVar "requirement")) (EVar "owner")) (EVar "program")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "VmBackend")) (EVar "domain")) (EVar "program"))))) (ELam ((PVar "object")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry")))))))))))
(DTypeSig true "lowerPreparedVm" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "CProgram")))))))
(DFunDef false "lowerPreparedVm" ((PVar "config") (PVar "owner") (PVar "facts") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PTuple (PVar "coreD") (PVar "modulesD") (PVar "origins")) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "core")) (EVar "modules"))) (DoLet false false (PVar "loweredFacts") (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EVar "facts"))) (DoLet false false (PVar "declarations") (EBinOp "++" (EVar "coreD") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesD")))) (DoLet false false (PVar "unreached") (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "loweredFacts")) (EListLit)) (EApp (EVar "dceFilter") (EVar "declarations")))) (DoLet false false (PCon "CProgram" (PVar "bindings") PWild PWild PWild PWild (PVar "sourceFacts")) (EVar "unreached")) (DoLet false false (PVar "entries") (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "sourceFacts")) (EVar "name")) (EVar "owner"))) (EListLit (EVar "name")) (EListLit)))) (EVar "bindings"))) (DoLet false false (PVar "initializers") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name"))))) (EApp (EVar "valueRoots") (EVar "declarations")))) (DoExpr (EApp (EApp (EVar "reachClosedProgram") (EBinOp "++" (EVar "entries") (EVar "initializers"))) (EVar "unreached")))))
(DTypeSig true "runScalarObject" (TyFun (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runScalarObject" () (EApp (EVar "runScalarWithArgs") (EListLit)))
(DTypeSig false "runScalarWithArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "BytecodeObject") (TyCon "Int") (TyCon "Int")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "runScalarWithArgs" ((PVar "arguments") (PTuple (PVar "object") (PVar "entry") (PVar "kind"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EVar "entry")) (EVar "kind")))))))
(DTypeSig false "runtimeObjectBytes" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "B.Bytes"))))
(DFunDef false "runtimeObjectBytes" ((PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EVar "nativeCalls"))) (ELam ((PVar "available")) (ELet false (PVar "names") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "call")) (ELet false PWild (EAnnot (EVar "call") (TyCon "NativeCall")) (ETuple (EFieldAccess (EVar "call") "key") (ELit LUnit))))) (EVar "available"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "encodeObject") (EVar "object")))))))))
(DData Abstract "PreparedVm" () ((variant "PreparedVm" (ConNamed (field "object" (TyCon "BytecodeObject")) (field "entry" (TyCon "Int")) (field "bytes" (TyCon "B.Bytes"))))) ())
(DTypeSig true "prepareExecutedVm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm"))))))))
(DFunDef false "prepareExecutedVm" ((PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (ELet false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped")) (ELet false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts")) (ELet false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compilePreparedVm") (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "runtime")) (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules"))) (EVar "core")) (EVar "modules"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")))))))))))))
(DTypeSig true "runPreparedVm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "runPreparedVm" ((PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EFieldAccess (EVar "prepared") "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "runExecutedVm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "runExecutedVm" ((PVar "paths") (PVar "reporting") (PVar "arguments") (PVar "outputs") (PVar "runtime") (PVar "facts") (PVar "trees")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "prepareExecutedVm") (EVar "paths")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "trees"))) (ELam ((PVar "prepared")) (EMatch (EVar "reporting") (arm (PCon "None") () (EApp (EApp (EVar "runPreparedVm") (EVar "arguments")) (EVar "prepared"))) (arm (PCon "Some" (PVar "spec")) () (EBlock (DoLet false false (PVar "report") (EApp (EApp (EVar "prepareVmReport") (EVar "spec")) (EFieldAccess (EFieldAccess (EVar "prepared") "object") "sites"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "vmExecuteReported") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments")) (EFieldAccess (EVar "prepared") "entry")) (EFieldAccess (EVar "report") "entries")) (EFieldAccess (EVar "report") "fallback")) (EFieldAccess (EVar "report") "envelope")) (EFieldAccess (EVar "report") "clean")))))))))
(DTypeSig false "checkRuntimeExterns" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Reference")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkRuntimeExterns" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkRuntimeExterns" ((PVar "names") (PCons (PCon "RuntimeExtern" (PVar "name")) (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")) (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EVar "rest")) (EApp (EVar "Err") (EBinOp "++" (ELit (LString "unsupported runtime extern: ")) (EVar "name")))))
(DFunDef false "checkRuntimeExterns" ((PVar "names") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EVar "rest")))
