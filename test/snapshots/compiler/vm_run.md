# META
source_lines=407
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
import backend.bc_emit.{emitProgramObject, emitProgramObjectWithNatives}
import backend.bc_emit_impls.{libraryImplFrames}
import backend.bc_native_exports.{
  classifyLibraryBindings, LibraryLinks(..), libraryTypeNames
}
import backend.bc_object.{
  BytecodeObject, FunctionCode, Reference(..), encodeObject
}
import backend.bc_validate.{validateObject}
import backend.emit_plan.{buildEmitPlan, buildEmitPlanWithIdentity}
import backend.package_identity.{PackageIdentity(..), renderIdentityDefect}
import backend.package_interface.{
  PackageInterface(..), interfaceDigest, missingExports
}
import backend.package_plan.{planPackage, PackagePlan(..), PackageInstance(..)}
import backend.emit_target.{Backend(..)}
import backend.dispatch_reach.{reachClosedProgram}
import backend.extern_catalog.{runtimeDomain}
import frontend.ast.{Decl, externDecls}
import types.program_facts.{ProgramFacts(..), withSymbolOrigins}
import types.private_mangle.{mangleUnitsEvFor}
import types.capability_manifest.{ManifestRequirement}
import ir.core_ir_lower.{lowerProgramEmitChecked, wholeProgramConfig}
import ir.core_pass.{PassConfig, defaultPassConfig}
import ir.core_ir.{
  CProgram(..), CBind(..), CImplEntry(..), DeclFacts, originModule,
  isModuleMain, implOwner, entryKey
}
import support.ordmap.{omKeys, omFromNames, omEmpty, omHasKey}
import ir.dce.{dceFilter, valueRoots}
import bytes as B
import string.{join, startsWith}
import list.{lookup}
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

public export data PreparedVm = PreparedVm {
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

-- What a program linked against a package holds: the library rows it calls by
-- native reference, the library instances it imports, the library impl frames
-- left in its object (always 0 for an accepted program) and the library
-- bindings that stay in bytecode, by class (`LibraryLinks`).
public export data LinkCounts = LinkCounts {
  linked : Int,
  instances : Int,
  libraryFrames : Int,
  synthesized : Int,
  specialised : Int,
  lifted : Int,
  dead : Int,
  kept : Int,
}

-- Prepares the program for `run --engine vm` against [pkg]: the object
-- calls the package's functions and values by native reference, imports its
-- instances, and names the package's digest and the library modules the
-- program loads. Every reference is checked against the package interface before
-- any bytecode is emitted. [stdlibRoot] is the directory the loader read the
-- library modules from and [fingerprint] the fingerprint of its sources
-- (`stdlibFingerprint`): the program's library bodies are lowered from them, so
-- a package built from other sources is refused before anything is lowered.
export
prepareLinkedVm : PackageInterface ->
  String ->
  String ->
  List (String, String) ->
  DriveOutputs ->
  List Decl ->
  ProgramFacts ->
  (List Decl, List (String, List Decl)) ->
  Result String (PreparedVm, LinkCounts)
prepareLinkedVm pkg fingerprint stdlibRoot paths outputs runtime facts (core, unstamped) =
  do
    _ <- refuseOtherSources pkg fingerprint
    let modules = stampModulePaths paths unstamped
    _ <- refuseShadowingModules pkg stdlibRoot paths modules
    let externFacts =
      withCheckedExternSources
        checkedFfiExternTypeNamesModules
        outputs
        core
        modules
        facts
    let (EntryKey owner _) = mainEntryKey modules
    let program =
      lowerPreparedVm
        defaultPassConfig
        owner
        (factsForExecutedTrees externFacts modules)
        core
        modules
    let domain = runtimeDomain (externDecls runtime)
    let libs = pkg.modules
    let links =
      classifyLibraryBindings libs (row => missingExports pkg [row]) program
    planned <- mapErr
      (join "; ")
      (planPackage (buildEmitPlan LlvmBackend domain program) program)
    let importedKeys = linkInstances pkg planned program
    let plan = buildEmitPlanWithIdentity VmBackend domain pkg.identity program
    let identityDefects = match plan.identity
      Ok _ => []
      Err defects => map renderIdentityDefect defects
    let refusals =
      links.refused
        ++ (match importedKeys
          Err messages => messages
          Ok _ => [])
        ++ identityDefects
        ++ map
          (ty => "library type \{ty} has no identity in the package")
          (filter
            (ty => not (omHasKey ty pkg.identity.types))
            (libraryTypeNames libs program))
    _ <- if isEmpty refusals then
      Ok ()
    else
      Err
        "the program does not link against the package:\n  \{join "\n  " refusals}"
    imported <- mapErr (join "; ") importedKeys
    emitted <- mapErr
      display
      (emitProgramObjectWithNatives
        links.natives
        imported
        (executedMainRequirement modules)
        owner
        program
        plan)
    let (CProgram _ _ _ _ _ declared) = program
    let frames = libraryImplFrames libs program emitted
    _ <- if frames == 0 then
      Ok ()
    else
      Err "the object holds \{frames} library impl frames"
    let object = { emitted |
      package = Some (interfaceDigest pkg),
      needs = filter (m => elem m ("core" :: map fst modules)) libs,
    }
    _ <- mapErr display (validateObject object)
    entry <- entryIndex owner declared object.functions
    bytes <- runtimeObjectBytes object
    Ok (
      PreparedVm object entry bytes,
      LinkCounts {
        linked = length links.natives,
        instances = length imported,
        libraryFrames = frames,
        synthesized = links.synthesized,
        specialised = links.specialised,
        lifted = links.lifted,
        dead = links.dead,
        kept = links.kept,
      },
    )

-- The program's library bodies are lowered from the stdlib sources that hash to
-- [fingerprint]; constructor ordinals and layouts are derived from them again
-- here, so a package built from other sources would disagree with the program
-- with no row to show it.
refuseOtherSources : PackageInterface -> String -> Result String Unit
refuseOtherSources pkg fingerprint =
  if pkg.identity.fingerprint == fingerprint then
    Ok ()
  else
    Err
      "the package was built from other stdlib sources than the program is lowered against: package fingerprint \{pkg.identity.fingerprint}, sources fingerprint \{fingerprint}"

-- A program module with the id of a package module would bind to the
-- package's code of that name, so it is refused unless it was read from the
-- library root the package was built from.
refuseShadowingModules : PackageInterface ->
  String ->
  List (String, String) ->
  List (String, List Decl) ->
  Result String Unit
refuseShadowingModules pkg stdlibRoot paths modules =
  let shadows =
    filter
      (mid =>
        elem mid pkg.modules
          && not
            (optionOr
              False
              (map (startsWith "\{stdlibRoot}/") (lookup mid paths))))
      (map fst modules)
  match shadows
    [] => Ok ()
    mid :: _ =>
      Err
        "module \{mid} is also a module of the package; a program module cannot take a package module's name"

-- The library instances the program's impls need, each with the package's row
-- for it, or the library impl keys the package lacks.
linkInstances : PackageInterface ->
  PackagePlan ->
  CProgram ->
  Result (List String) (List String)
linkInstances pkg planned (CProgram _ _ _ impls _ facts) =
  let theirs =
    M.fromList
      (map ((row : PackageInstance) => (row.key, row)) pkg.plan.instances)
  let mine =
    M.fromList
      (map ((row : PackageInstance) => (row.key, row)) planned.instances)
  let keys =
    filter
      (key => match implOwner facts key
        Some owner => elem owner pkg.modules
        None => False)
      (omKeys (omFromNames (map entryKey impls) omEmpty))
  let results =
    map
      (key =>
        let label = "\{optionOr "" (implOwner facts key)} impl \{key}"
        match (M.get key mine, M.get key theirs)
          (Some a, Some b) =>
            if a.supers == b.supers
              && a.requirements == b.requirements
              && a.slots == b.slots then
              Ok key
            else
              Err
                "\{label}: the package's instance has other supers, requirements or slots"
          (None, _) => Err "\{label}: the program's plan has no row for it"
          (_, None) => Err "\{label}: not an instance of the package")
      keys
  let messages = flatMap failure results
  if isEmpty messages then
    mapErr (message => [message]) (traverse (result => result) results)
  else
    Err messages

failure : Result String a -> List String
failure (Err message) = [message]
failure (Ok _) = []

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
(DUse false (UseGroup ("backend" "bc_emit") ((mem "emitProgramObject" false) (mem "emitProgramObjectWithNatives" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "libraryImplFrames" false))))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "classifyLibraryBindings" false) (mem "LibraryLinks" true) (mem "libraryTypeNames" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "bc_validate") ((mem "validateObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true) (mem "renderIdentityDefect" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "PackageInterface" true) (mem "interfaceDigest" false) (mem "missingExports" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "planPackage" false) (mem "PackagePlan" true) (mem "PackageInstance" true))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachClosedProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "externDecls" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "wholeProgramConfig" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false) (mem "defaultPassConfig" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "DeclFacts" false) (mem "originModule" false) (mem "isModuleMain" false) (mem "implOwner" false) (mem "entryKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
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
(DData Public "PreparedVm" () ((variant "PreparedVm" (ConNamed (field "object" (TyCon "BytecodeObject")) (field "entry" (TyCon "Int")) (field "bytes" (TyCon "B.Bytes"))))) ())
(DTypeSig true "prepareExecutedVm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm"))))))))
(DFunDef false "prepareExecutedVm" ((PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (ELet false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped")) (ELet false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts")) (ELet false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compilePreparedVm") (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "runtime")) (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules"))) (EVar "core")) (EVar "modules"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")))))))))))))
(DData Public "LinkCounts" () ((variant "LinkCounts" (ConNamed (field "linked" (TyCon "Int")) (field "instances" (TyCon "Int")) (field "libraryFrames" (TyCon "Int")) (field "synthesized" (TyCon "Int")) (field "specialised" (TyCon "Int")) (field "lifted" (TyCon "Int")) (field "dead" (TyCon "Int")) (field "kept" (TyCon "Int"))))) ())
(DTypeSig true "prepareLinkedVm" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))))))
(DFunDef false "prepareLinkedVm" ((PVar "pkg") (PVar "fingerprint") (PVar "stdlibRoot") (PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint"))) (ELam (PWild) (ELet false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "refuseShadowingModules") (EVar "pkg")) (EVar "stdlibRoot")) (EVar "paths")) (EVar "modules"))) (ELam (PWild) (ELet false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts")) (ELet false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules")) (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (EVar "defaultPassConfig")) (EVar "owner")) (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules"))) (EVar "core")) (EVar "modules")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (ELet false (PVar "libs") (EFieldAccess (EVar "pkg") "modules") (ELet false (PVar "links") (EApp (EApp (EApp (EVar "classifyLibraryBindings") (EVar "libs")) (ELam ((PVar "row")) (EApp (EApp (EVar "missingExports") (EVar "pkg")) (EListLit (EVar "row"))))) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program"))) (EVar "program")))) (ELam ((PVar "planned")) (ELet false (PVar "importedKeys") (EApp (EApp (EApp (EVar "linkInstances") (EVar "pkg")) (EVar "planned")) (EVar "program")) (ELet false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EFieldAccess (EVar "pkg") "identity")) (EVar "program")) (ELet false (PVar "identityDefects") (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EVar "map") (EVar "renderIdentityDefect")) (EVar "defects")))) (ELet false (PVar "refusals") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "links") "refused") (EMatch (EVar "importedKeys") (arm (PCon "Err" (PVar "messages")) () (EVar "messages")) (arm (PCon "Ok" PWild) () (EListLit)))) (EVar "identityDefects")) (EApp (EApp (EVar "map") (ELam ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "library type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " has no identity in the package"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "ty")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "ty")) (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "types"))))) (EApp (EApp (EVar "libraryTypeNames") (EVar "libs")) (EVar "program"))))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "refusals")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the program does not link against the package:\n  ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n  "))) (EVar "refusals")))) (ELit (LString "")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EVar "importedKeys"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectWithNatives") (EFieldAccess (EVar "links") "natives")) (EVar "imported")) (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "program")) (EVar "plan")))) (ELam ((PVar "emitted")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (ELet false (PVar "frames") (EApp (EApp (EApp (EVar "libraryImplFrames") (EVar "libs")) (EVar "program")) (EVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "frames") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the object holds ")) (EApp (EVar "$core.display") (EVar "frames"))) (ELit (LString " library impl frames")))))) (ELam (PWild) (ELet false (PVar "object") (ERecordUpdate (EVar "emitted") ((fa "package" (EApp (EVar "Some") (EApp (EVar "interfaceDigest") (EVar "pkg")))) (fa "needs" (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EApp (EVar "elem") (EVar "m")) (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "modules")))))) (EVar "libs"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "validateObject") (EVar "object")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")) (ERecordCreate "LinkCounts" ((fa "linked" (EApp (EVar "length") (EFieldAccess (EVar "links") "natives"))) (fa "instances" (EApp (EVar "length") (EVar "imported"))) (fa "libraryFrames" (EVar "frames")) (fa "synthesized" (EFieldAccess (EVar "links") "synthesized")) (fa "specialised" (EFieldAccess (EVar "links") "specialised")) (fa "lifted" (EFieldAccess (EVar "links") "lifted")) (fa "dead" (EFieldAccess (EVar "links") "dead")) (fa "kept" (EFieldAccess (EVar "links") "kept")))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "refuseOtherSources" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "refuseOtherSources" ((PVar "pkg") (PVar "fingerprint")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint") (EVar "fingerprint")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package was built from other stdlib sources than the program is lowered against: package fingerprint ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint"))) (ELit (LString ", sources fingerprint "))) (EApp (EVar "$core.display") (EVar "fingerprint"))) (ELit (LString ""))))))
(DTypeSig false "refuseShadowingModules" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "refuseShadowingModules" ((PVar "pkg") (PVar "stdlibRoot") (PVar "paths") (PVar "modules")) (EBlock (DoLet false false (PVar "shadows") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "mid")) (EFieldAccess (EVar "pkg") "modules")) (EApp (EVar "not") (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "map") (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))))) (EApp (EApp (EVar "lookup") (EVar "mid")) (EVar "paths")))))))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "modules")))) (DoExpr (EMatch (EVar "shadows") (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "mid") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "module ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is also a module of the package; a program module cannot take a package module's name")))))))))
(DTypeSig false "linkInstances" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linkInstances" ((PVar "pkg") (PVar "planned") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "theirs") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EFieldAccess (EVar "pkg") "plan") "instances")))) (DoLet false false (PVar "mine") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EVar "planned") "instances")))) (DoLet false false (PVar "keys") (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EVar "elem") (EVar "owner")) (EFieldAccess (EVar "pkg") "modules"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoLet false false (PVar "results") (EApp (EApp (EVar "map") (ELam ((PVar "key")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key"))))) (ELit (LString " impl "))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "mine")) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "theirs"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "supers") (EFieldAccess (EVar "b") "supers")) (EBinOp "==" (EFieldAccess (EVar "a") "requirements") (EFieldAccess (EVar "b") "requirements"))) (EBinOp "==" (EFieldAccess (EVar "a") "slots") (EFieldAccess (EVar "b") "slots"))) (EApp (EVar "Ok") (EVar "key")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the package's instance has other supers, requirements or slots")))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the program's plan has no row for it"))))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not an instance of the package")))))))))) (EVar "keys"))) (DoLet false false (PVar "messages") (EApp (EApp (EVar "flatMap") (EVar "failure")) (EVar "results"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "messages")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "message")) (EListLit (EVar "message")))) (EApp (EApp (EVar "traverse") (ELam ((PVar "result")) (EVar "result"))) (EVar "results"))) (EApp (EVar "Err") (EVar "messages"))))))
(DTypeSig false "failure" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failure" ((PCon "Err" (PVar "message"))) (EListLit (EVar "message")))
(DFunDef false "failure" ((PCon "Ok" PWild)) (EListLit))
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
(DUse false (UseGroup ("backend" "bc_emit") ((mem "emitProgramObject" false) (mem "emitProgramObjectWithNatives" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "libraryImplFrames" false))))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "classifyLibraryBindings" false) (mem "LibraryLinks" true) (mem "libraryTypeNames" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "bc_validate") ((mem "validateObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true) (mem "renderIdentityDefect" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "PackageInterface" true) (mem "interfaceDigest" false) (mem "missingExports" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "planPackage" false) (mem "PackagePlan" true) (mem "PackageInstance" true))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachClosedProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "externDecls" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "wholeProgramConfig" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false) (mem "defaultPassConfig" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "DeclFacts" false) (mem "originModule" false) (mem "isModuleMain" false) (mem "implOwner" false) (mem "entryKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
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
(DData Public "PreparedVm" () ((variant "PreparedVm" (ConNamed (field "object" (TyCon "BytecodeObject")) (field "entry" (TyCon "Int")) (field "bytes" (TyCon "B.Bytes"))))) ())
(DTypeSig true "prepareExecutedVm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm"))))))))
(DFunDef false "prepareExecutedVm" ((PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (ELet false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped")) (ELet false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts")) (ELet false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compilePreparedVm") (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "runtime")) (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules"))) (EVar "core")) (EVar "modules"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")))))))))))))
(DData Public "LinkCounts" () ((variant "LinkCounts" (ConNamed (field "linked" (TyCon "Int")) (field "instances" (TyCon "Int")) (field "libraryFrames" (TyCon "Int")) (field "synthesized" (TyCon "Int")) (field "specialised" (TyCon "Int")) (field "lifted" (TyCon "Int")) (field "dead" (TyCon "Int")) (field "kept" (TyCon "Int"))))) ())
(DTypeSig true "prepareLinkedVm" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))))))
(DFunDef false "prepareLinkedVm" ((PVar "pkg") (PVar "fingerprint") (PVar "stdlibRoot") (PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint"))) (ELam (PWild) (ELet false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "refuseShadowingModules") (EVar "pkg")) (EVar "stdlibRoot")) (EVar "paths")) (EVar "modules"))) (ELam (PWild) (ELet false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts")) (ELet false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules")) (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (EVar "defaultPassConfig")) (EVar "owner")) (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules"))) (EVar "core")) (EVar "modules")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (ELet false (PVar "libs") (EFieldAccess (EVar "pkg") "modules") (ELet false (PVar "links") (EApp (EApp (EApp (EVar "classifyLibraryBindings") (EVar "libs")) (ELam ((PVar "row")) (EApp (EApp (EVar "missingExports") (EVar "pkg")) (EListLit (EVar "row"))))) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program"))) (EVar "program")))) (ELam ((PVar "planned")) (ELet false (PVar "importedKeys") (EApp (EApp (EApp (EVar "linkInstances") (EVar "pkg")) (EVar "planned")) (EVar "program")) (ELet false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EFieldAccess (EVar "pkg") "identity")) (EVar "program")) (ELet false (PVar "identityDefects") (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EMethodRef "map") (EVar "renderIdentityDefect")) (EVar "defects")))) (ELet false (PVar "refusals") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "links") "refused") (EMatch (EVar "importedKeys") (arm (PCon "Err" (PVar "messages")) () (EVar "messages")) (arm (PCon "Ok" PWild) () (EListLit)))) (EVar "identityDefects")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "library type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " has no identity in the package"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "ty")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "ty")) (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "types"))))) (EApp (EApp (EVar "libraryTypeNames") (EVar "libs")) (EVar "program"))))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "refusals")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the program does not link against the package:\n  ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n  "))) (EVar "refusals")))) (ELit (LString "")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EVar "importedKeys"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectWithNatives") (EFieldAccess (EVar "links") "natives")) (EVar "imported")) (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "program")) (EVar "plan")))) (ELam ((PVar "emitted")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (ELet false (PVar "frames") (EApp (EApp (EApp (EVar "libraryImplFrames") (EVar "libs")) (EVar "program")) (EVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "frames") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the object holds ")) (EApp (EVar "$core.display") (EVar "frames"))) (ELit (LString " library impl frames")))))) (ELam (PWild) (ELet false (PVar "object") (ERecordUpdate (EVar "emitted") ((fa "package" (EApp (EVar "Some") (EApp (EVar "interfaceDigest") (EVar "pkg")))) (fa "needs" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EApp (EDictApp "elem") (EVar "m")) (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "modules")))))) (EVar "libs"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "validateObject") (EVar "object")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")) (ERecordCreate "LinkCounts" ((fa "linked" (EApp (EMethodRef "length") (EFieldAccess (EVar "links") "natives"))) (fa "instances" (EApp (EMethodRef "length") (EVar "imported"))) (fa "libraryFrames" (EVar "frames")) (fa "synthesized" (EFieldAccess (EVar "links") "synthesized")) (fa "specialised" (EFieldAccess (EVar "links") "specialised")) (fa "lifted" (EFieldAccess (EVar "links") "lifted")) (fa "dead" (EFieldAccess (EVar "links") "dead")) (fa "kept" (EFieldAccess (EVar "links") "kept")))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "refuseOtherSources" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "refuseOtherSources" ((PVar "pkg") (PVar "fingerprint")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint") (EVar "fingerprint")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package was built from other stdlib sources than the program is lowered against: package fingerprint ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint"))) (ELit (LString ", sources fingerprint "))) (EApp (EVar "$core.display") (EVar "fingerprint"))) (ELit (LString ""))))))
(DTypeSig false "refuseShadowingModules" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "refuseShadowingModules" ((PVar "pkg") (PVar "stdlibRoot") (PVar "paths") (PVar "modules")) (EBlock (DoLet false false (PVar "shadows") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "mid")) (EFieldAccess (EVar "pkg") "modules")) (EApp (EVar "not") (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EMethodRef "map") (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))))) (EApp (EApp (EVar "lookup") (EVar "mid")) (EVar "paths")))))))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "modules")))) (DoExpr (EMatch (EVar "shadows") (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "mid") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "module ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is also a module of the package; a program module cannot take a package module's name")))))))))
(DTypeSig false "linkInstances" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linkInstances" ((PVar "pkg") (PVar "planned") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "theirs") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EFieldAccess (EVar "pkg") "plan") "instances")))) (DoLet false false (PVar "mine") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EVar "planned") "instances")))) (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EDictApp "elem") (EVar "owner")) (EFieldAccess (EVar "pkg") "modules"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoLet false false (PVar "results") (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key"))))) (ELit (LString " impl "))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "mine")) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "theirs"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "supers") (EFieldAccess (EVar "b") "supers")) (EBinOp "==" (EFieldAccess (EVar "a") "requirements") (EFieldAccess (EVar "b") "requirements"))) (EBinOp "==" (EFieldAccess (EVar "a") "slots") (EFieldAccess (EVar "b") "slots"))) (EApp (EVar "Ok") (EVar "key")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the package's instance has other supers, requirements or slots")))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the program's plan has no row for it"))))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not an instance of the package")))))))))) (EVar "keys"))) (DoLet false false (PVar "messages") (EApp (EApp (EDictApp "flatMap") (EVar "failure")) (EVar "results"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "messages")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "message")) (EListLit (EVar "message")))) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "result")) (EVar "result"))) (EVar "results"))) (EApp (EVar "Err") (EVar "messages"))))))
(DTypeSig false "failure" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failure" ((PCon "Err" (PVar "message"))) (EListLit (EVar "message")))
(DFunDef false "failure" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig true "runPreparedVm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "runPreparedVm" ((PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EFieldAccess (EVar "prepared") "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "runExecutedVm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "runExecutedVm" ((PVar "paths") (PVar "reporting") (PVar "arguments") (PVar "outputs") (PVar "runtime") (PVar "facts") (PVar "trees")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "prepareExecutedVm") (EVar "paths")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "trees"))) (ELam ((PVar "prepared")) (EMatch (EVar "reporting") (arm (PCon "None") () (EApp (EApp (EVar "runPreparedVm") (EVar "arguments")) (EVar "prepared"))) (arm (PCon "Some" (PVar "spec")) () (EBlock (DoLet false false (PVar "report") (EApp (EApp (EVar "prepareVmReport") (EVar "spec")) (EFieldAccess (EFieldAccess (EVar "prepared") "object") "sites"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "vmExecuteReported") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments")) (EFieldAccess (EVar "prepared") "entry")) (EFieldAccess (EVar "report") "entries")) (EFieldAccess (EVar "report") "fallback")) (EFieldAccess (EVar "report") "envelope")) (EFieldAccess (EVar "report") "clean")))))))))
(DTypeSig false "checkRuntimeExterns" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Reference")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkRuntimeExterns" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkRuntimeExterns" ((PVar "names") (PCons (PCon "RuntimeExtern" (PVar "name")) (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")) (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EVar "rest")) (EApp (EVar "Err") (EBinOp "++" (ELit (LString "unsupported runtime extern: ")) (EVar "name")))))
(DFunDef false "checkRuntimeExterns" ((PVar "names") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EVar "rest")))
