# META
source_lines=637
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
  classifyLibraryBindings, LibraryLinks(..), HeldInBytecode, libraryTypeNames,
  retainedProgram
}
import backend.bc_object.{
  BytecodeObject, FunctionCode, Reference(..), SiteFile(..), encodeObject
}
import backend.bc_validate.{validateObject}
import backend.emit_plan.{buildEmitPlan, buildEmitPlanWithIdentity}
import backend.extern_requirements.{planExterns}
import backend.package_identity.{
  PackageIdentity(..), IdentityPlan(..), renderIdentityDefect, packageFileMark
}
import backend.package_interface.{
  PackageInterface(..), interfaceDigest, missingExports, decodeInterface
}
import tools.stdlib_fingerprint.{stdlibFingerprint}
import backend.package_plan.{planPackage, PackagePlan(..), PackageInstance(..)}
import backend.emit_target.{Backend(..)}
import backend.dispatch_reach.{reachClosedProgram}
import backend.extern_catalog.{runtimeDomain}
import frontend.ast.{Decl, externDecls}
import types.program_facts.{ProgramFacts(..), withSymbolOrigins}
import types.private_mangle.{mangleUnitsEvFor}
import types.capability_manifest.{ManifestRequirement}
import ir.core_ir_lower.{
  lowerProgramEmitChecked, wholeProgramConfig, indexTwinNames
}
import ir.core_pass.{PassConfig, defaultPassConfig}
import ir.core_ir.{
  CProgram(..), CBind(..), CImplEntry(..), DeclFacts, originModule,
  isModuleMain, implOwner, entryKey
}
import support.ordmap.{omKeys, omFromNames, omEmpty, omHasKey}
import ir.dce.{dceFilter, valueRoots}
import bytes as B
import string.{join, startsWith, replaceAll, stripPrefix}
import list.{lookup, partitionResults, nub}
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
  let (modules, executedFacts, owner) =
    executedUnits paths outputs facts core unstamped
  (object, entry) <- compilePreparedVm
    (executedMainRequirement modules)
    owner
    runtime
    executedFacts
    core
    modules
  bytes <- runtimeObjectBytes object
  Ok (PreparedVm object entry bytes)

-- The program's modules with the paths they were read from stamped, the facts
-- its lowering reads, and the id of its entry module.
executedUnits : List (String, String) ->
  DriveOutputs ->
  ProgramFacts ->
  List Decl ->
  List (String, List Decl) ->
  (List (String, List Decl), ProgramFacts, String)
executedUnits paths outputs facts core unstamped =
  let modules = stampModulePaths paths unstamped
  let externFacts =
    withCheckedExternSources
      checkedFfiExternTypeNamesModules
      outputs
      core
      modules
      facts
  let (EntryKey owner _) = mainEntryKey modules
  (modules, factsForExecutedTrees externFacts modules, owner)

-- What a program linked against a package holds: the library rows it calls by
-- native reference, the library instances it imports, the library impl frames
-- left in its object (always 0 for an accepted program) and the library
-- bindings that stay in bytecode, by class (`LibraryLinks`).
public export data LinkCounts = LinkCounts {
  linked : Int,
  instances : Int,
  libraryFrames : Int,
  held : HeldInBytecode,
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
    let (modules, executedFacts, owner) =
      executedUnits paths outputs facts core unstamped
    _ <- refuseShadowingModules pkg stdlibRoot paths (map fst modules)
    let program =
      lowerPreparedVm
        { defaultPassConfig | noInline = indexTwinNames }
        owner
        executedFacts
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
    let wholePlan =
      buildEmitPlanWithIdentity VmBackend domain pkg.identity program
    let retained = retainedProgram (links.natives ++ links.deadNames) program
    let plan = { wholePlan |
      externRequirements = planExterns VmBackend domain retained,
    }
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
        retained
        plan)
    let (CProgram _ _ _ _ _ declared) = program
    let frames = libraryImplFrames libs program emitted
    _ <- if frames == 0 then
      Ok ()
    else
      Err "the object holds \{frames} library impl frames"
    identity <- mapErr
      (_ => "internal: the refusals gate passed an invalid planned identity")
      plan.identity
    let siteFiles = linkedSiteFiles stdlibRoot pkg.identity identity
    let object = { emitted |
      package = Some (interfaceDigest pkg),
      needs =
        needsInProgramOrder
          libs
          (map (row => row.module) plan.globalInit.moduleOrder)
          ("core" :: map fst modules),
      siteFiles = siteFiles,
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
        held = links.held,
      },
    )

-- The file table a loader joins to its binary's own: each file of the package
-- under the root the program was lowered against (the path `medaka build`
-- prints; the package names a file by `packageFileMark` and its path below
-- the root), then each file the program adds to the package's.
export
linkedSiteFiles : String -> PackageIdentity -> IdentityPlan -> List SiteFile
linkedSiteFiles stdlibRoot pkg plan =
  map
      ((name, id) => SiteFile id "\{stdlibRoot}/\{belowPrefix name}")
      (M.entries pkg.files)
    ++ flatMap
      ((name, id) => if omHasKey name pkg.files then [] else [SiteFile id name])
      (M.entries plan.files)

belowPrefix : String -> String
belowPrefix name = optionOr name (stripPrefix packageFileMark name)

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
  List String ->
  Result String Unit
refuseShadowingModules pkg stdlibRoot paths ids =
  let shadows =
    filter
      (mid =>
        elem mid pkg.modules
          && not
            (optionOr
              False
              (map (startsWith "\{stdlibRoot}/") (lookup mid paths))))
      ids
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
  let (messages, linked) = partitionResults results
  if isEmpty messages then Ok linked else Err messages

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
  runPreparedReporting reporting arguments prepared

runPreparedReporting : Option VmReportSpec ->
  List String ->
  PreparedVm ->
  <IO> Result String Unit
runPreparedReporting None arguments prepared = runPreparedVm arguments prepared
runPreparedReporting (Some spec) arguments prepared =
  let report = prepareVmReport spec prepared.object.sites
  vmExecuteReported
    (B.lendByteBlockUnsafe prepared.bytes)
    arguments
    prepared.entry
    report.entries
    report.fallback
    report.envelope
    report.clean

-- The library modules a program loads, in the order the program itself
-- initialises them (`medaka build`'s order, every module its plan places), then
-- any loaded library module the plan does not place, in package order. The
-- object's `needs` carries this order and the loader keeps it, so an
-- initialiser runs after the modules it reads exactly as in a native program.
export
needsInProgramOrder : List String -> List String -> List String -> List String
needsInProgramOrder libs programOrder loaded =
  let wanted = names => filter (m => elem m libs && elem m loaded) names
  let placed = nub (wanted programOrder)
  placed ++ filter (m => not (elem m placed)) (wanted libs)

-- How `run --engine vm` treats the package linked into this binary:
-- `MEDAKA_VM_LINK` is `auto` (the default: link when the package applies and no
-- `--json` report is asked for, else run the closed object), `require` (a
-- package that does not apply, or a `--json` report, is refused) or `closed`
-- (never link).
public export data VmLinkPolicy =
  | LinkAuto
  | LinkRequire
  | LinkClosed
  deriving (Eq, Debug)

export
parseVmLinkPolicy : String -> Result String VmLinkPolicy
parseVmLinkPolicy "" = Ok LinkAuto
parseVmLinkPolicy "auto" = Ok LinkAuto
parseVmLinkPolicy "require" = Ok LinkRequire
parseVmLinkPolicy "closed" = Ok LinkClosed
parseVmLinkPolicy other =
  Err "MEDAKA_VM_LINK=\{other}: expected auto, require or closed"

export
vmLinkPolicy : Unit -> <IO> Result String VmLinkPolicy
vmLinkPolicy _ = parseVmLinkPolicy (optionOr "" (getEnv "MEDAKA_VM_LINK"))

-- Whether the package in this binary applies to the program: it was built from
-- the stdlib sources the program is lowered from ([fingerprint], read under
-- [stdlibRoot]), and no program module takes a package module's id unless it
-- was read from that root. `Err` names the reason it does not apply.
export
packageApplies : Option PackageInterface ->
  String ->
  String ->
  List (String, String) ->
  List String ->
  Result String Unit
packageApplies None _ _ _ _ = Err "this binary carries no package"
packageApplies (Some pkg) fingerprint stdlibRoot paths ids = do
  _ <- refuseOtherSources pkg fingerprint
  refuseShadowingModules pkg stdlibRoot paths ids

-- The path a program takes: against the package, as the closed object (with
-- the reason the package was not used) or not at all.
public export data VmPath =
  | ViaPackage
  | ViaClosed String
  | Refused String
  deriving (Eq, Debug)

-- The path for [policy] when the package's applicability is [applicable] and
-- [reported] says a `--json` report was asked for. The report names each
-- trap's file and range from the object's own sites, which only the closed
-- object carries for library code, so a report is never run against the
-- package.
export
vmPathFor : VmLinkPolicy -> Bool -> Result String Unit -> VmPath
vmPathFor LinkClosed _ _ = ViaClosed "MEDAKA_VM_LINK=closed"
vmPathFor LinkAuto True _ = ViaClosed jsonReportReason
vmPathFor LinkRequire True _ =
  Refused "MEDAKA_VM_LINK=require: \{jsonReportReason}"
vmPathFor _ False (Ok _) = ViaPackage
vmPathFor LinkRequire False (Err reason) =
  Refused "MEDAKA_VM_LINK=require: the package does not apply: \{reason}"
vmPathFor LinkAuto False (Err reason) = ViaClosed reason

jsonReportReason : String
jsonReportReason =
  "a --json report names the closed object's sites, so the package is not used"

-- What `MEDAKA_VM_LINK_REPORT` is told about one run: the counts of a program
-- linked against the package, or why it ran closed or was refused.
public export data LinkReport =
  | ReportLinked LinkCounts
  | ReportClosed String
  | ReportRefused String

-- The one line `MEDAKA_VM_LINK_REPORT` receives.
export
linkReportLine : LinkReport -> String
linkReportLine (ReportLinked counts) =
  linkReportCounts "linked" counts.linked counts.instances counts.libraryFrames
linkReportLine (ReportClosed reason) =
  linkReportCounts "closed" 0 0 0 ++ linkReportReason reason
linkReportLine (ReportRefused reason) =
  linkReportCounts "refused" 0 0 0 ++ linkReportReason reason

linkReportCounts : String -> Int -> Int -> Int -> String
linkReportCounts path linked instances frames =
  "path=\{path} linked=\{linked} instances=\{instances} libraryFrames=\{frames}"

linkReportReason : String -> String
linkReportReason "" = ""
linkReportReason reason =
  " reason=\{reason |> replaceAll ":\n  " ": " |> replaceAll "\n  " "; " |> replaceAll "\n" " "}"

writeLinkReport : LinkReport -> <IO> Result String Unit
writeLinkReport report = match getEnv "MEDAKA_VM_LINK_REPORT"
  None => Ok ()
  Some "" => Ok ()
  Some file => writeLinkReportFile file (linkReportLine report ++ "\n")

-- Reports [reason] as a refusal and fails with it.
refuseWith : String -> <IO> Result String a
refuseWith reason = do
  _ <- writeLinkReport (ReportRefused reason)
  Err reason

-- Writes [line] to the `MEDAKA_VM_LINK_REPORT` file [file]; a failure names the
-- variable and the path, which the system's own message does not.
writeLinkReportFile : String -> String -> <IO> Result String Unit
writeLinkReportFile file line =
  mapErr
    (reason =>
      "MEDAKA_VM_LINK_REPORT=\{file}: cannot write the link report: \{reason}")
    (writeFile file line)

-- The package interface linked into this binary, or None when it links none.
binaryPackage : Unit -> <IO> Result String (Option PackageInterface)
binaryPackage _ = match vmPackageInterface ()
  None => Ok None
  Some text => match decodeInterface text
    Ok pkg => Ok (Some pkg)
    Err reason =>
      Err
        "the package interface linked into this binary does not decode: \{reason}"

-- The fingerprint of the stdlib under [stdlibRoot], read as the CLI read it.
sourcesFingerprint : String -> <FileRead> Result String String
sourcesFingerprint stdlibRoot = do
  rsrc <- readFile "\{stdlibRoot}/runtime.mdk"
  csrc <- readFile "\{stdlibRoot}/core.mdk"
  stdlibFingerprint stdlibRoot rsrc csrc

-- Runs the checked program on the VM against the package in this binary when it
-- applies, as the closed object when it does not (unless
-- `MEDAKA_VM_LINK=require`), and refuses when it applies but disagrees with the
-- program. [stdlibRoot] is the directory the loader read the library modules
-- from.
export
runVmProgram : String ->
  List (String, String) ->
  Option VmReportSpec ->
  List String ->
  DriveOutputs ->
  List Decl ->
  ProgramFacts ->
  (List Decl, List (String, List Decl)) ->
  <IO, FileRead> Result String Unit
runVmProgram stdlibRoot paths reporting arguments outputs runtime facts trees =
  do
    policy <- vmLinkPolicy ()
    package <- if policy == LinkClosed then Ok None else binaryPackage ()
    let fingerprint = match package
      Some _ => sourcesFingerprint stdlibRoot
      None => Err "no package"
    let applicable = match (package, fingerprint)
      (Some _, Err reason) =>
        Err "cannot fingerprint the stdlib under \{stdlibRoot}: \{reason}"
      (_, Ok sources) =>
        packageApplies package sources stdlibRoot paths (map fst (snd trees))
      (None, _) => packageApplies None "" stdlibRoot paths []
    match (vmPathFor policy (isSome reporting) applicable, package, fingerprint)
      (Refused reason, _, _) => refuseWith reason
      (ViaClosed reason, _, _) => do
        _ <- writeLinkReport (ReportClosed reason)
        runExecutedVm paths reporting arguments outputs runtime facts trees
      (ViaPackage, Some pkg, Ok sources) => do
        let linked =
          prepareLinkedVm
            pkg
            sources
            stdlibRoot
            paths
            outputs
            runtime
            facts
            trees
        match linked
          Err reason => refuseWith reason
          Ok (prepared, counts) => do
            _ <- writeLinkReport (ReportLinked counts)
            runPreparedReporting reporting arguments prepared
      (ViaPackage, _, _) =>
        Err "internal: the package applies but this binary has none"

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
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "classifyLibraryBindings" false) (mem "LibraryLinks" true) (mem "HeldInBytecode" false) (mem "libraryTypeNames" false) (mem "retainedProgram" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "SiteFile" true) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "bc_validate") ((mem "validateObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "planExterns" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true) (mem "IdentityPlan" true) (mem "renderIdentityDefect" false) (mem "packageFileMark" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "PackageInterface" true) (mem "interfaceDigest" false) (mem "missingExports" false) (mem "decodeInterface" false))))
(DUse false (UseGroup ("tools" "stdlib_fingerprint") ((mem "stdlibFingerprint" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "planPackage" false) (mem "PackagePlan" true) (mem "PackageInstance" true))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachClosedProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "externDecls" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "wholeProgramConfig" false) (mem "indexTwinNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false) (mem "defaultPassConfig" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "DeclFacts" false) (mem "originModule" false) (mem "isModuleMain" false) (mem "implOwner" false) (mem "entryKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false) (mem "replaceAll" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "partitionResults" false) (mem "nub" false))))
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
(DFunDef false "prepareExecutedVm" ((PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (ELet false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EVar "paths")) (EVar "outputs")) (EVar "facts")) (EVar "core")) (EVar "unstamped")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compilePreparedVm") (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "runtime")) (EVar "executedFacts")) (EVar "core")) (EVar "modules"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")))))))))))
(DTypeSig false "executedUnits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ProgramFacts") (TyCon "String"))))))))
(DFunDef false "executedUnits" ((PVar "paths") (PVar "outputs") (PVar "facts") (PVar "core") (PVar "unstamped")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped"))) (DoLet false false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts"))) (DoLet false false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules"))) (DoExpr (ETuple (EVar "modules") (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules")) (EVar "owner")))))
(DData Public "LinkCounts" () ((variant "LinkCounts" (ConNamed (field "linked" (TyCon "Int")) (field "instances" (TyCon "Int")) (field "libraryFrames" (TyCon "Int")) (field "held" (TyCon "HeldInBytecode"))))) ())
(DTypeSig true "prepareLinkedVm" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))))))
(DFunDef false "prepareLinkedVm" ((PVar "pkg") (PVar "fingerprint") (PVar "stdlibRoot") (PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint"))) (ELam (PWild) (ELet false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EVar "paths")) (EVar "outputs")) (EVar "facts")) (EVar "core")) (EVar "unstamped")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "refuseShadowingModules") (EVar "pkg")) (EVar "stdlibRoot")) (EVar "paths")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "modules")))) (ELam (PWild) (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (ERecordUpdate (EVar "defaultPassConfig") ((fa "noInline" (EVar "indexTwinNames"))))) (EVar "owner")) (EVar "executedFacts")) (EVar "core")) (EVar "modules")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (ELet false (PVar "libs") (EFieldAccess (EVar "pkg") "modules") (ELet false (PVar "links") (EApp (EApp (EApp (EVar "classifyLibraryBindings") (EVar "libs")) (ELam ((PVar "row")) (EApp (EApp (EVar "missingExports") (EVar "pkg")) (EListLit (EVar "row"))))) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program"))) (EVar "program")))) (ELam ((PVar "planned")) (ELet false (PVar "importedKeys") (EApp (EApp (EApp (EVar "linkInstances") (EVar "pkg")) (EVar "planned")) (EVar "program")) (ELet false (PVar "wholePlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EFieldAccess (EVar "pkg") "identity")) (EVar "program")) (ELet false (PVar "retained") (EApp (EApp (EVar "retainedProgram") (EBinOp "++" (EFieldAccess (EVar "links") "natives") (EFieldAccess (EVar "links") "deadNames"))) (EVar "program")) (ELet false (PVar "plan") (ERecordUpdate (EVar "wholePlan") ((fa "externRequirements" (EApp (EApp (EApp (EVar "planExterns") (EVar "VmBackend")) (EVar "domain")) (EVar "retained"))))) (ELet false (PVar "identityDefects") (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EVar "map") (EVar "renderIdentityDefect")) (EVar "defects")))) (ELet false (PVar "refusals") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "links") "refused") (EMatch (EVar "importedKeys") (arm (PCon "Err" (PVar "messages")) () (EVar "messages")) (arm (PCon "Ok" PWild) () (EListLit)))) (EVar "identityDefects")) (EApp (EApp (EVar "map") (ELam ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "library type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " has no identity in the package"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "ty")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "ty")) (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "types"))))) (EApp (EApp (EVar "libraryTypeNames") (EVar "libs")) (EVar "program"))))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "refusals")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the program does not link against the package:\n  ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n  "))) (EVar "refusals")))) (ELit (LString "")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EVar "importedKeys"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectWithNatives") (EFieldAccess (EVar "links") "natives")) (EVar "imported")) (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "retained")) (EVar "plan")))) (ELam ((PVar "emitted")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (ELet false (PVar "frames") (EApp (EApp (EApp (EVar "libraryImplFrames") (EVar "libs")) (EVar "program")) (EVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "frames") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the object holds ")) (EApp (EVar "$core.display") (EVar "frames"))) (ELit (LString " library impl frames")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam (PWild) (ELit (LString "internal: the refusals gate passed an invalid planned identity")))) (EFieldAccess (EVar "plan") "identity"))) (ELam ((PVar "identity")) (ELet false (PVar "siteFiles") (EApp (EApp (EApp (EVar "linkedSiteFiles") (EVar "stdlibRoot")) (EFieldAccess (EVar "pkg") "identity")) (EVar "identity")) (ELet false (PVar "object") (ERecordUpdate (EVar "emitted") ((fa "package" (EApp (EVar "Some") (EApp (EVar "interfaceDigest") (EVar "pkg")))) (fa "needs" (EApp (EApp (EApp (EVar "needsInProgramOrder") (EVar "libs")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EFieldAccess (EFieldAccess (EVar "plan") "globalInit") "moduleOrder"))) (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "modules"))))) (fa "siteFiles" (EVar "siteFiles")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "validateObject") (EVar "object")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")) (ERecordCreate "LinkCounts" ((fa "linked" (EApp (EVar "length") (EFieldAccess (EVar "links") "natives"))) (fa "instances" (EApp (EVar "length") (EVar "imported"))) (fa "libraryFrames" (EVar "frames")) (fa "held" (EFieldAccess (EVar "links") "held"))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig true "linkedSiteFiles" (TyFun (TyCon "String") (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "IdentityPlan") (TyApp (TyCon "List") (TyCon "SiteFile"))))))
(DFunDef false "linkedSiteFiles" ((PVar "stdlibRoot") (PVar "pkg") (PVar "plan")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "id"))) (EApp (EApp (EVar "SiteFile") (EVar "id")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "belowPrefix") (EVar "name")))) (ELit (LString "")))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "pkg") "files"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "name") (PVar "id"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "pkg") "files")) (EListLit) (EListLit (EApp (EApp (EVar "SiteFile") (EVar "id")) (EVar "name")))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "plan") "files")))))
(DTypeSig false "belowPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "belowPrefix" ((PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EVar "packageFileMark")) (EVar "name"))))
(DTypeSig false "refuseOtherSources" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "refuseOtherSources" ((PVar "pkg") (PVar "fingerprint")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint") (EVar "fingerprint")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package was built from other stdlib sources than the program is lowered against: package fingerprint ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint"))) (ELit (LString ", sources fingerprint "))) (EApp (EVar "$core.display") (EVar "fingerprint"))) (ELit (LString ""))))))
(DTypeSig false "refuseShadowingModules" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "refuseShadowingModules" ((PVar "pkg") (PVar "stdlibRoot") (PVar "paths") (PVar "ids")) (EBlock (DoLet false false (PVar "shadows") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "mid")) (EFieldAccess (EVar "pkg") "modules")) (EApp (EVar "not") (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "map") (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))))) (EApp (EApp (EVar "lookup") (EVar "mid")) (EVar "paths")))))))) (EVar "ids"))) (DoExpr (EMatch (EVar "shadows") (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "mid") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "module ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is also a module of the package; a program module cannot take a package module's name")))))))))
(DTypeSig false "linkInstances" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linkInstances" ((PVar "pkg") (PVar "planned") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "theirs") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EFieldAccess (EVar "pkg") "plan") "instances")))) (DoLet false false (PVar "mine") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EVar "planned") "instances")))) (DoLet false false (PVar "keys") (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EVar "elem") (EVar "owner")) (EFieldAccess (EVar "pkg") "modules"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoLet false false (PVar "results") (EApp (EApp (EVar "map") (ELam ((PVar "key")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key"))))) (ELit (LString " impl "))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "mine")) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "theirs"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "supers") (EFieldAccess (EVar "b") "supers")) (EBinOp "==" (EFieldAccess (EVar "a") "requirements") (EFieldAccess (EVar "b") "requirements"))) (EBinOp "==" (EFieldAccess (EVar "a") "slots") (EFieldAccess (EVar "b") "slots"))) (EApp (EVar "Ok") (EVar "key")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the package's instance has other supers, requirements or slots")))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the program's plan has no row for it"))))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not an instance of the package")))))))))) (EVar "keys"))) (DoLet false false (PTuple (PVar "messages") (PVar "linked")) (EApp (EVar "partitionResults") (EVar "results"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "messages")) (EApp (EVar "Ok") (EVar "linked")) (EApp (EVar "Err") (EVar "messages"))))))
(DTypeSig true "runPreparedVm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "runPreparedVm" ((PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EFieldAccess (EVar "prepared") "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "runExecutedVm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "runExecutedVm" ((PVar "paths") (PVar "reporting") (PVar "arguments") (PVar "outputs") (PVar "runtime") (PVar "facts") (PVar "trees")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "prepareExecutedVm") (EVar "paths")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "trees"))) (ELam ((PVar "prepared")) (EApp (EApp (EApp (EVar "runPreparedReporting") (EVar "reporting")) (EVar "arguments")) (EVar "prepared")))))
(DTypeSig false "runPreparedReporting" (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "runPreparedReporting" ((PCon "None") (PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "runPreparedVm") (EVar "arguments")) (EVar "prepared")))
(DFunDef false "runPreparedReporting" ((PCon "Some" (PVar "spec")) (PVar "arguments") (PVar "prepared")) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EVar "prepareVmReport") (EVar "spec")) (EFieldAccess (EFieldAccess (EVar "prepared") "object") "sites"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "vmExecuteReported") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments")) (EFieldAccess (EVar "prepared") "entry")) (EFieldAccess (EVar "report") "entries")) (EFieldAccess (EVar "report") "fallback")) (EFieldAccess (EVar "report") "envelope")) (EFieldAccess (EVar "report") "clean")))))
(DTypeSig true "needsInProgramOrder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "needsInProgramOrder" ((PVar "libs") (PVar "programOrder") (PVar "loaded")) (EBlock (DoLet false false (PVar "wanted") (ELam ((PVar "names")) (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "m")) (EVar "libs")) (EApp (EApp (EVar "elem") (EVar "m")) (EVar "loaded"))))) (EVar "names")))) (DoLet false false (PVar "placed") (EApp (EVar "nub") (EApp (EVar "wanted") (EVar "programOrder")))) (DoExpr (EBinOp "++" (EVar "placed") (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "m")) (EVar "placed"))))) (EApp (EVar "wanted") (EVar "libs")))))))
(DData Public "VmLinkPolicy" () ((variant "LinkAuto" (ConPos)) (variant "LinkRequire" (ConPos)) (variant "LinkClosed" (ConPos))) ())
(DImpl true "Eq" ((TyCon "VmLinkPolicy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LinkAuto") (PCon "LinkAuto")) () (EVar "True")) (arm (PTuple (PCon "LinkRequire") (PCon "LinkRequire")) () (EVar "True")) (arm (PTuple (PCon "LinkClosed") (PCon "LinkClosed")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmLinkPolicy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LinkAuto") () (ELit (LString "LinkAuto"))) (arm (PCon "LinkRequire") () (ELit (LString "LinkRequire"))) (arm (PCon "LinkClosed") () (ELit (LString "LinkClosed")))))))
(DTypeSig true "parseVmLinkPolicy" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmLinkPolicy"))))
(DFunDef false "parseVmLinkPolicy" ((PLit (LString ""))) (EApp (EVar "Ok") (EVar "LinkAuto")))
(DFunDef false "parseVmLinkPolicy" ((PLit (LString "auto"))) (EApp (EVar "Ok") (EVar "LinkAuto")))
(DFunDef false "parseVmLinkPolicy" ((PLit (LString "require"))) (EApp (EVar "Ok") (EVar "LinkRequire")))
(DFunDef false "parseVmLinkPolicy" ((PLit (LString "closed"))) (EApp (EVar "Ok") (EVar "LinkClosed")))
(DFunDef false "parseVmLinkPolicy" ((PVar "other")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK=")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ": expected auto, require or closed")))))
(DTypeSig true "vmLinkPolicy" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmLinkPolicy")))))
(DFunDef false "vmLinkPolicy" (PWild) (EApp (EVar "parseVmLinkPolicy") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_VM_LINK"))))))
(DTypeSig true "packageApplies" (TyFun (TyApp (TyCon "Option") (TyCon "PackageInterface")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "packageApplies" ((PCon "None") PWild PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "this binary carries no package"))))
(DFunDef false "packageApplies" ((PCon "Some" (PVar "pkg")) (PVar "fingerprint") (PVar "stdlibRoot") (PVar "paths") (PVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "refuseShadowingModules") (EVar "pkg")) (EVar "stdlibRoot")) (EVar "paths")) (EVar "ids")))))
(DData Public "VmPath" () ((variant "ViaPackage" (ConPos)) (variant "ViaClosed" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "VmPath")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ViaPackage") (PCon "ViaPackage")) () (EVar "True")) (arm (PTuple (PCon "ViaClosed" (PVar "$der$a0")) (PCon "ViaClosed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Refused" (PVar "$der$a0")) (PCon "Refused" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmPath")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ViaPackage") () (ELit (LString "ViaPackage"))) (arm (PCon "ViaClosed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ViaClosed ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Refused" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Refused ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "vmPathFor" (TyFun (TyCon "VmLinkPolicy") (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyCon "VmPath")))))
(DFunDef false "vmPathFor" ((PCon "LinkClosed") PWild PWild) (EApp (EVar "ViaClosed") (ELit (LString "MEDAKA_VM_LINK=closed"))))
(DFunDef false "vmPathFor" ((PCon "LinkAuto") (PCon "True") PWild) (EApp (EVar "ViaClosed") (EVar "jsonReportReason")))
(DFunDef false "vmPathFor" ((PCon "LinkRequire") (PCon "True") PWild) (EApp (EVar "Refused") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK=require: ")) (EApp (EVar "$core.display") (EVar "jsonReportReason"))) (ELit (LString "")))))
(DFunDef false "vmPathFor" (PWild (PCon "False") (PCon "Ok" PWild)) (EVar "ViaPackage"))
(DFunDef false "vmPathFor" ((PCon "LinkRequire") (PCon "False") (PCon "Err" (PVar "reason"))) (EApp (EVar "Refused") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK=require: the package does not apply: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "")))))
(DFunDef false "vmPathFor" ((PCon "LinkAuto") (PCon "False") (PCon "Err" (PVar "reason"))) (EApp (EVar "ViaClosed") (EVar "reason")))
(DTypeSig false "jsonReportReason" (TyCon "String"))
(DFunDef false "jsonReportReason" () (ELit (LString "a --json report names the closed object's sites, so the package is not used")))
(DData Public "LinkReport" () ((variant "ReportLinked" (ConPos (TyCon "LinkCounts"))) (variant "ReportClosed" (ConPos (TyCon "String"))) (variant "ReportRefused" (ConPos (TyCon "String")))) ())
(DTypeSig true "linkReportLine" (TyFun (TyCon "LinkReport") (TyCon "String")))
(DFunDef false "linkReportLine" ((PCon "ReportLinked" (PVar "counts"))) (EApp (EApp (EApp (EApp (EVar "linkReportCounts") (ELit (LString "linked"))) (EFieldAccess (EVar "counts") "linked")) (EFieldAccess (EVar "counts") "instances")) (EFieldAccess (EVar "counts") "libraryFrames")))
(DFunDef false "linkReportLine" ((PCon "ReportClosed" (PVar "reason"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "linkReportCounts") (ELit (LString "closed"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "linkReportReason") (EVar "reason"))))
(DFunDef false "linkReportLine" ((PCon "ReportRefused" (PVar "reason"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "linkReportCounts") (ELit (LString "refused"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "linkReportReason") (EVar "reason"))))
(DTypeSig false "linkReportCounts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "linkReportCounts" ((PVar "path") (PVar "linked") (PVar "instances") (PVar "frames")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "path=")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " linked="))) (EApp (EVar "$core.display") (EVar "linked"))) (ELit (LString " instances="))) (EApp (EVar "$core.display") (EVar "instances"))) (ELit (LString " libraryFrames="))) (EApp (EVar "$core.display") (EVar "frames"))) (ELit (LString ""))))
(DTypeSig false "linkReportReason" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "linkReportReason" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "linkReportReason" ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString " reason=")) (EApp (EVar "$core.display") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "reason") (EApp (EApp (EVar "replaceAll") (ELit (LString ":\n  "))) (ELit (LString ": ")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\n  "))) (ELit (LString "; ")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\n"))) (ELit (LString " ")))))) (ELit (LString ""))))
(DTypeSig false "writeLinkReport" (TyFun (TyCon "LinkReport") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeLinkReport" ((PVar "report")) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_VM_LINK_REPORT"))) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EVar "writeLinkReportFile") (EVar "file")) (EBinOp "++" (EApp (EVar "linkReportLine") (EVar "report")) (ELit (LString "\n")))))))
(DTypeSig false "refuseWith" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))))
(DFunDef false "refuseWith" ((PVar "reason")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportRefused") (EVar "reason")))) (ELam (PWild) (EApp (EVar "Err") (EVar "reason")))))
(DTypeSig false "writeLinkReportFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeLinkReportFile" ((PVar "file") (PVar "line")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK_REPORT=")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": cannot write the link report: "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "line"))))
(DTypeSig false "binaryPackage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PackageInterface"))))))
(DFunDef false "binaryPackage" (PWild) (EMatch (EApp (EVar "vmPackageInterface") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "decodeInterface") (EVar "text")) (arm (PCon "Ok" (PVar "pkg")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "pkg")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the package interface linked into this binary does not decode: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "")))))))))
(DTypeSig false "sourcesFingerprint" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "sourcesFingerprint" ((PVar "stdlibRoot")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/runtime.mdk"))))) (ELam ((PVar "rsrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/core.mdk"))))) (ELam ((PVar "csrc")) (EApp (EApp (EApp (EVar "stdlibFingerprint") (EVar "stdlibRoot")) (EVar "rsrc")) (EVar "csrc")))))))
(DTypeSig true "runVmProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))))))
(DFunDef false "runVmProgram" ((PVar "stdlibRoot") (PVar "paths") (PVar "reporting") (PVar "arguments") (PVar "outputs") (PVar "runtime") (PVar "facts") (PVar "trees")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmLinkPolicy") (ELit LUnit))) (ELam ((PVar "policy")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "policy") (EVar "LinkClosed")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "binaryPackage") (ELit LUnit)))) (ELam ((PVar "package")) (ELet false (PVar "fingerprint") (EMatch (EVar "package") (arm (PCon "Some" PWild) () (EApp (EVar "sourcesFingerprint") (EVar "stdlibRoot"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "no package"))))) (ELet false (PVar "applicable") (EMatch (ETuple (EVar "package") (EVar "fingerprint")) (arm (PTuple (PCon "Some" PWild) (PCon "Err" (PVar "reason"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot fingerprint the stdlib under ")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Ok" (PVar "sources"))) () (EApp (EApp (EApp (EApp (EApp (EVar "packageApplies") (EVar "package")) (EVar "sources")) (EVar "stdlibRoot")) (EVar "paths")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "snd") (EVar "trees"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "packageApplies") (EVar "None")) (ELit (LString ""))) (EVar "stdlibRoot")) (EVar "paths")) (EListLit)))) (EMatch (ETuple (EApp (EApp (EApp (EVar "vmPathFor") (EVar "policy")) (EApp (EVar "isSome") (EVar "reporting"))) (EVar "applicable")) (EVar "package") (EVar "fingerprint")) (arm (PTuple (PCon "Refused" (PVar "reason")) PWild PWild) () (EApp (EVar "refuseWith") (EVar "reason"))) (arm (PTuple (PCon "ViaClosed" (PVar "reason")) PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportClosed") (EVar "reason")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runExecutedVm") (EVar "paths")) (EVar "reporting")) (EVar "arguments")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "trees"))))) (arm (PTuple (PCon "ViaPackage") (PCon "Some" (PVar "pkg")) (PCon "Ok" (PVar "sources"))) () (ELet false (PVar "linked") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prepareLinkedVm") (EVar "pkg")) (EVar "sources")) (EVar "stdlibRoot")) (EVar "paths")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "trees")) (EMatch (EVar "linked") (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuseWith") (EVar "reason"))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "counts"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportLinked") (EVar "counts")))) (ELam (PWild) (EApp (EApp (EApp (EVar "runPreparedReporting") (EVar "reporting")) (EVar "arguments")) (EVar "prepared")))))))) (arm (PTuple (PCon "ViaPackage") PWild PWild) () (EApp (EVar "Err") (ELit (LString "internal: the package applies but this binary has none"))))))))))))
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
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "classifyLibraryBindings" false) (mem "LibraryLinks" true) (mem "HeldInBytecode" false) (mem "libraryTypeNames" false) (mem "retainedProgram" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "SiteFile" true) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "bc_validate") ((mem "validateObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "planExterns" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true) (mem "IdentityPlan" true) (mem "renderIdentityDefect" false) (mem "packageFileMark" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "PackageInterface" true) (mem "interfaceDigest" false) (mem "missingExports" false) (mem "decodeInterface" false))))
(DUse false (UseGroup ("tools" "stdlib_fingerprint") ((mem "stdlibFingerprint" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "planPackage" false) (mem "PackagePlan" true) (mem "PackageInstance" true))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "dispatch_reach") ((mem "reachClosedProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "externDecls" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "wholeProgramConfig" false) (mem "indexTwinNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false) (mem "defaultPassConfig" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "DeclFacts" false) (mem "originModule" false) (mem "isModuleMain" false) (mem "implOwner" false) (mem "entryKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false) (mem "replaceAll" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "partitionResults" false) (mem "nub" false))))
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
(DFunDef false "prepareExecutedVm" ((PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (ELet false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EVar "paths")) (EVar "outputs")) (EVar "facts")) (EVar "core")) (EVar "unstamped")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compilePreparedVm") (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "runtime")) (EVar "executedFacts")) (EVar "core")) (EVar "modules"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")))))))))))
(DTypeSig false "executedUnits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ProgramFacts") (TyCon "String"))))))))
(DFunDef false "executedUnits" ((PVar "paths") (PVar "outputs") (PVar "facts") (PVar "core") (PVar "unstamped")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped"))) (DoLet false false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts"))) (DoLet false false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules"))) (DoExpr (ETuple (EVar "modules") (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules")) (EVar "owner")))))
(DData Public "LinkCounts" () ((variant "LinkCounts" (ConNamed (field "linked" (TyCon "Int")) (field "instances" (TyCon "Int")) (field "libraryFrames" (TyCon "Int")) (field "held" (TyCon "HeldInBytecode"))))) ())
(DTypeSig true "prepareLinkedVm" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))))))
(DFunDef false "prepareLinkedVm" ((PVar "pkg") (PVar "fingerprint") (PVar "stdlibRoot") (PVar "paths") (PVar "outputs") (PVar "runtime") (PVar "facts") (PTuple (PVar "core") (PVar "unstamped"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint"))) (ELam (PWild) (ELet false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EVar "paths")) (EVar "outputs")) (EVar "facts")) (EVar "core")) (EVar "unstamped")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "refuseShadowingModules") (EVar "pkg")) (EVar "stdlibRoot")) (EVar "paths")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "modules")))) (ELam (PWild) (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (ERecordUpdate (EVar "defaultPassConfig") ((fa "noInline" (EVar "indexTwinNames"))))) (EVar "owner")) (EVar "executedFacts")) (EVar "core")) (EVar "modules")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))) (ELet false (PVar "libs") (EFieldAccess (EVar "pkg") "modules") (ELet false (PVar "links") (EApp (EApp (EApp (EVar "classifyLibraryBindings") (EVar "libs")) (ELam ((PVar "row")) (EApp (EApp (EVar "missingExports") (EVar "pkg")) (EListLit (EVar "row"))))) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program"))) (EVar "program")))) (ELam ((PVar "planned")) (ELet false (PVar "importedKeys") (EApp (EApp (EApp (EVar "linkInstances") (EVar "pkg")) (EVar "planned")) (EVar "program")) (ELet false (PVar "wholePlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EFieldAccess (EVar "pkg") "identity")) (EVar "program")) (ELet false (PVar "retained") (EApp (EApp (EVar "retainedProgram") (EBinOp "++" (EFieldAccess (EVar "links") "natives") (EFieldAccess (EVar "links") "deadNames"))) (EVar "program")) (ELet false (PVar "plan") (ERecordUpdate (EVar "wholePlan") ((fa "externRequirements" (EApp (EApp (EApp (EVar "planExterns") (EVar "VmBackend")) (EVar "domain")) (EVar "retained"))))) (ELet false (PVar "identityDefects") (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EMethodRef "map") (EVar "renderIdentityDefect")) (EVar "defects")))) (ELet false (PVar "refusals") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "links") "refused") (EMatch (EVar "importedKeys") (arm (PCon "Err" (PVar "messages")) () (EVar "messages")) (arm (PCon "Ok" PWild) () (EListLit)))) (EVar "identityDefects")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "library type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " has no identity in the package"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "ty")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "ty")) (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "types"))))) (EApp (EApp (EVar "libraryTypeNames") (EVar "libs")) (EVar "program"))))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "refusals")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the program does not link against the package:\n  ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n  "))) (EVar "refusals")))) (ELit (LString "")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EVar "importedKeys"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectWithNatives") (EFieldAccess (EVar "links") "natives")) (EVar "imported")) (EApp (EVar "executedMainRequirement") (EVar "modules"))) (EVar "owner")) (EVar "retained")) (EVar "plan")))) (ELam ((PVar "emitted")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (ELet false (PVar "frames") (EApp (EApp (EApp (EVar "libraryImplFrames") (EVar "libs")) (EVar "program")) (EVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "frames") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the object holds ")) (EApp (EVar "$core.display") (EVar "frames"))) (ELit (LString " library impl frames")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam (PWild) (ELit (LString "internal: the refusals gate passed an invalid planned identity")))) (EFieldAccess (EVar "plan") "identity"))) (ELam ((PVar "identity")) (ELet false (PVar "siteFiles") (EApp (EApp (EApp (EVar "linkedSiteFiles") (EVar "stdlibRoot")) (EFieldAccess (EVar "pkg") "identity")) (EVar "identity")) (ELet false (PVar "object") (ERecordUpdate (EVar "emitted") ((fa "package" (EApp (EVar "Some") (EApp (EVar "interfaceDigest") (EVar "pkg")))) (fa "needs" (EApp (EApp (EApp (EVar "needsInProgramOrder") (EVar "libs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EFieldAccess (EFieldAccess (EVar "plan") "globalInit") "moduleOrder"))) (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "modules"))))) (fa "siteFiles" (EVar "siteFiles")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "validateObject") (EVar "object")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "PreparedVm") (EVar "object")) (EVar "entry")) (EVar "bytes")) (ERecordCreate "LinkCounts" ((fa "linked" (EApp (EMethodRef "length") (EFieldAccess (EVar "links") "natives"))) (fa "instances" (EApp (EMethodRef "length") (EVar "imported"))) (fa "libraryFrames" (EVar "frames")) (fa "held" (EFieldAccess (EVar "links") "held"))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig true "linkedSiteFiles" (TyFun (TyCon "String") (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "IdentityPlan") (TyApp (TyCon "List") (TyCon "SiteFile"))))))
(DFunDef false "linkedSiteFiles" ((PVar "stdlibRoot") (PVar "pkg") (PVar "plan")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "id"))) (EApp (EApp (EVar "SiteFile") (EVar "id")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "belowPrefix") (EVar "name")))) (ELit (LString "")))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "pkg") "files"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "name") (PVar "id"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "pkg") "files")) (EListLit) (EListLit (EApp (EApp (EVar "SiteFile") (EVar "id")) (EVar "name")))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "plan") "files")))))
(DTypeSig false "belowPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "belowPrefix" ((PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EVar "packageFileMark")) (EVar "name"))))
(DTypeSig false "refuseOtherSources" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "refuseOtherSources" ((PVar "pkg") (PVar "fingerprint")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint") (EVar "fingerprint")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package was built from other stdlib sources than the program is lowered against: package fingerprint ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint"))) (ELit (LString ", sources fingerprint "))) (EApp (EVar "$core.display") (EVar "fingerprint"))) (ELit (LString ""))))))
(DTypeSig false "refuseShadowingModules" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "refuseShadowingModules" ((PVar "pkg") (PVar "stdlibRoot") (PVar "paths") (PVar "ids")) (EBlock (DoLet false false (PVar "shadows") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "mid")) (EFieldAccess (EVar "pkg") "modules")) (EApp (EVar "not") (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EMethodRef "map") (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))))) (EApp (EApp (EVar "lookup") (EVar "mid")) (EVar "paths")))))))) (EVar "ids"))) (DoExpr (EMatch (EVar "shadows") (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PVar "mid") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "module ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " is also a module of the package; a program module cannot take a package module's name")))))))))
(DTypeSig false "linkInstances" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linkInstances" ((PVar "pkg") (PVar "planned") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "theirs") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EFieldAccess (EVar "pkg") "plan") "instances")))) (DoLet false false (PVar "mine") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EVar "planned") "instances")))) (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EDictApp "elem") (EVar "owner")) (EFieldAccess (EVar "pkg") "modules"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoLet false false (PVar "results") (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key"))))) (ELit (LString " impl "))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "mine")) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "theirs"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "supers") (EFieldAccess (EVar "b") "supers")) (EBinOp "==" (EFieldAccess (EVar "a") "requirements") (EFieldAccess (EVar "b") "requirements"))) (EBinOp "==" (EFieldAccess (EVar "a") "slots") (EFieldAccess (EVar "b") "slots"))) (EApp (EVar "Ok") (EVar "key")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the package's instance has other supers, requirements or slots")))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the program's plan has no row for it"))))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not an instance of the package")))))))))) (EVar "keys"))) (DoLet false false (PTuple (PVar "messages") (PVar "linked")) (EApp (EVar "partitionResults") (EVar "results"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "messages")) (EApp (EVar "Ok") (EVar "linked")) (EApp (EVar "Err") (EVar "messages"))))))
(DTypeSig true "runPreparedVm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "runPreparedVm" ((PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EFieldAccess (EVar "prepared") "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "runExecutedVm" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "runExecutedVm" ((PVar "paths") (PVar "reporting") (PVar "arguments") (PVar "outputs") (PVar "runtime") (PVar "facts") (PVar "trees")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "prepareExecutedVm") (EVar "paths")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "trees"))) (ELam ((PVar "prepared")) (EApp (EApp (EApp (EVar "runPreparedReporting") (EVar "reporting")) (EVar "arguments")) (EVar "prepared")))))
(DTypeSig false "runPreparedReporting" (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "runPreparedReporting" ((PCon "None") (PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "runPreparedVm") (EVar "arguments")) (EVar "prepared")))
(DFunDef false "runPreparedReporting" ((PCon "Some" (PVar "spec")) (PVar "arguments") (PVar "prepared")) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EVar "prepareVmReport") (EVar "spec")) (EFieldAccess (EFieldAccess (EVar "prepared") "object") "sites"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "vmExecuteReported") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments")) (EFieldAccess (EVar "prepared") "entry")) (EFieldAccess (EVar "report") "entries")) (EFieldAccess (EVar "report") "fallback")) (EFieldAccess (EVar "report") "envelope")) (EFieldAccess (EVar "report") "clean")))))
(DTypeSig true "needsInProgramOrder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "needsInProgramOrder" ((PVar "libs") (PVar "programOrder") (PVar "loaded")) (EBlock (DoLet false false (PVar "wanted") (ELam ((PVar "names")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "m")) (EVar "libs")) (EApp (EApp (EDictApp "elem") (EVar "m")) (EVar "loaded"))))) (EVar "names")))) (DoLet false false (PVar "placed") (EApp (EVar "nub") (EApp (EVar "wanted") (EVar "programOrder")))) (DoExpr (EBinOp "++" (EVar "placed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "m")) (EVar "placed"))))) (EApp (EVar "wanted") (EVar "libs")))))))
(DData Public "VmLinkPolicy" () ((variant "LinkAuto" (ConPos)) (variant "LinkRequire" (ConPos)) (variant "LinkClosed" (ConPos))) ())
(DImpl true "Eq" ((TyCon "VmLinkPolicy")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LinkAuto") (PCon "LinkAuto")) () (EVar "True")) (arm (PTuple (PCon "LinkRequire") (PCon "LinkRequire")) () (EVar "True")) (arm (PTuple (PCon "LinkClosed") (PCon "LinkClosed")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmLinkPolicy")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LinkAuto") () (ELit (LString "LinkAuto"))) (arm (PCon "LinkRequire") () (ELit (LString "LinkRequire"))) (arm (PCon "LinkClosed") () (ELit (LString "LinkClosed")))))))
(DTypeSig true "parseVmLinkPolicy" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmLinkPolicy"))))
(DFunDef false "parseVmLinkPolicy" ((PLit (LString ""))) (EApp (EVar "Ok") (EVar "LinkAuto")))
(DFunDef false "parseVmLinkPolicy" ((PLit (LString "auto"))) (EApp (EVar "Ok") (EVar "LinkAuto")))
(DFunDef false "parseVmLinkPolicy" ((PLit (LString "require"))) (EApp (EVar "Ok") (EVar "LinkRequire")))
(DFunDef false "parseVmLinkPolicy" ((PLit (LString "closed"))) (EApp (EVar "Ok") (EVar "LinkClosed")))
(DFunDef false "parseVmLinkPolicy" ((PVar "other")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK=")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ": expected auto, require or closed")))))
(DTypeSig true "vmLinkPolicy" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmLinkPolicy")))))
(DFunDef false "vmLinkPolicy" (PWild) (EApp (EVar "parseVmLinkPolicy") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_VM_LINK"))))))
(DTypeSig true "packageApplies" (TyFun (TyApp (TyCon "Option") (TyCon "PackageInterface")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "packageApplies" ((PCon "None") PWild PWild PWild PWild) (EApp (EVar "Err") (ELit (LString "this binary carries no package"))))
(DFunDef false "packageApplies" ((PCon "Some" (PVar "pkg")) (PVar "fingerprint") (PVar "stdlibRoot") (PVar "paths") (PVar "ids")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "refuseShadowingModules") (EVar "pkg")) (EVar "stdlibRoot")) (EVar "paths")) (EVar "ids")))))
(DData Public "VmPath" () ((variant "ViaPackage" (ConPos)) (variant "ViaClosed" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "VmPath")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ViaPackage") (PCon "ViaPackage")) () (EVar "True")) (arm (PTuple (PCon "ViaClosed" (PVar "$der$a0")) (PCon "ViaClosed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Refused" (PVar "$der$a0")) (PCon "Refused" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmPath")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ViaPackage") () (ELit (LString "ViaPackage"))) (arm (PCon "ViaClosed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ViaClosed ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Refused" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Refused ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "vmPathFor" (TyFun (TyCon "VmLinkPolicy") (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyCon "VmPath")))))
(DFunDef false "vmPathFor" ((PCon "LinkClosed") PWild PWild) (EApp (EVar "ViaClosed") (ELit (LString "MEDAKA_VM_LINK=closed"))))
(DFunDef false "vmPathFor" ((PCon "LinkAuto") (PCon "True") PWild) (EApp (EVar "ViaClosed") (EVar "jsonReportReason")))
(DFunDef false "vmPathFor" ((PCon "LinkRequire") (PCon "True") PWild) (EApp (EVar "Refused") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK=require: ")) (EApp (EVar "$core.display") (EVar "jsonReportReason"))) (ELit (LString "")))))
(DFunDef false "vmPathFor" (PWild (PCon "False") (PCon "Ok" PWild)) (EVar "ViaPackage"))
(DFunDef false "vmPathFor" ((PCon "LinkRequire") (PCon "False") (PCon "Err" (PVar "reason"))) (EApp (EVar "Refused") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK=require: the package does not apply: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "")))))
(DFunDef false "vmPathFor" ((PCon "LinkAuto") (PCon "False") (PCon "Err" (PVar "reason"))) (EApp (EVar "ViaClosed") (EVar "reason")))
(DTypeSig false "jsonReportReason" (TyCon "String"))
(DFunDef false "jsonReportReason" () (ELit (LString "a --json report names the closed object's sites, so the package is not used")))
(DData Public "LinkReport" () ((variant "ReportLinked" (ConPos (TyCon "LinkCounts"))) (variant "ReportClosed" (ConPos (TyCon "String"))) (variant "ReportRefused" (ConPos (TyCon "String")))) ())
(DTypeSig true "linkReportLine" (TyFun (TyCon "LinkReport") (TyCon "String")))
(DFunDef false "linkReportLine" ((PCon "ReportLinked" (PVar "counts"))) (EApp (EApp (EApp (EApp (EVar "linkReportCounts") (ELit (LString "linked"))) (EFieldAccess (EVar "counts") "linked")) (EFieldAccess (EVar "counts") "instances")) (EFieldAccess (EVar "counts") "libraryFrames")))
(DFunDef false "linkReportLine" ((PCon "ReportClosed" (PVar "reason"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "linkReportCounts") (ELit (LString "closed"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "linkReportReason") (EVar "reason"))))
(DFunDef false "linkReportLine" ((PCon "ReportRefused" (PVar "reason"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "linkReportCounts") (ELit (LString "refused"))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "linkReportReason") (EVar "reason"))))
(DTypeSig false "linkReportCounts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "linkReportCounts" ((PVar "path") (PVar "linked") (PVar "instances") (PVar "frames")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "path=")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " linked="))) (EApp (EVar "$core.display") (EVar "linked"))) (ELit (LString " instances="))) (EApp (EVar "$core.display") (EVar "instances"))) (ELit (LString " libraryFrames="))) (EApp (EVar "$core.display") (EVar "frames"))) (ELit (LString ""))))
(DTypeSig false "linkReportReason" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "linkReportReason" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "linkReportReason" ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString " reason=")) (EApp (EVar "$core.display") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "reason") (EApp (EApp (EVar "replaceAll") (ELit (LString ":\n  "))) (ELit (LString ": ")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\n  "))) (ELit (LString "; ")))) (EApp (EApp (EVar "replaceAll") (ELit (LString "\n"))) (ELit (LString " ")))))) (ELit (LString ""))))
(DTypeSig false "writeLinkReport" (TyFun (TyCon "LinkReport") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeLinkReport" ((PVar "report")) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_VM_LINK_REPORT"))) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EVar "writeLinkReportFile") (EVar "file")) (EBinOp "++" (EApp (EVar "linkReportLine") (EVar "report")) (ELit (LString "\n")))))))
(DTypeSig false "refuseWith" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))))
(DFunDef false "refuseWith" ((PVar "reason")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportRefused") (EVar "reason")))) (ELam (PWild) (EApp (EVar "Err") (EVar "reason")))))
(DTypeSig false "writeLinkReportFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeLinkReportFile" ((PVar "file") (PVar "line")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK_REPORT=")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": cannot write the link report: "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "line"))))
(DTypeSig false "binaryPackage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "PackageInterface"))))))
(DFunDef false "binaryPackage" (PWild) (EMatch (EApp (EVar "vmPackageInterface") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "decodeInterface") (EVar "text")) (arm (PCon "Ok" (PVar "pkg")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "pkg")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the package interface linked into this binary does not decode: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "")))))))))
(DTypeSig false "sourcesFingerprint" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "sourcesFingerprint" ((PVar "stdlibRoot")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/runtime.mdk"))))) (ELam ((PVar "rsrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/core.mdk"))))) (ELam ((PVar "csrc")) (EApp (EApp (EApp (EVar "stdlibFingerprint") (EVar "stdlibRoot")) (EVar "rsrc")) (EVar "csrc")))))))
(DTypeSig true "runVmProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DriveOutputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ProgramFacts") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))))))
(DFunDef false "runVmProgram" ((PVar "stdlibRoot") (PVar "paths") (PVar "reporting") (PVar "arguments") (PVar "outputs") (PVar "runtime") (PVar "facts") (PVar "trees")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmLinkPolicy") (ELit LUnit))) (ELam ((PVar "policy")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "policy") (EVar "LinkClosed")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "binaryPackage") (ELit LUnit)))) (ELam ((PVar "package")) (ELet false (PVar "fingerprint") (EMatch (EVar "package") (arm (PCon "Some" PWild) () (EApp (EVar "sourcesFingerprint") (EVar "stdlibRoot"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "no package"))))) (ELet false (PVar "applicable") (EMatch (ETuple (EVar "package") (EVar "fingerprint")) (arm (PTuple (PCon "Some" PWild) (PCon "Err" (PVar "reason"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot fingerprint the stdlib under ")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Ok" (PVar "sources"))) () (EApp (EApp (EApp (EApp (EApp (EVar "packageApplies") (EVar "package")) (EVar "sources")) (EVar "stdlibRoot")) (EVar "paths")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "snd") (EVar "trees"))))) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "packageApplies") (EVar "None")) (ELit (LString ""))) (EVar "stdlibRoot")) (EVar "paths")) (EListLit)))) (EMatch (ETuple (EApp (EApp (EApp (EVar "vmPathFor") (EVar "policy")) (EApp (EVar "isSome") (EVar "reporting"))) (EVar "applicable")) (EVar "package") (EVar "fingerprint")) (arm (PTuple (PCon "Refused" (PVar "reason")) PWild PWild) () (EApp (EVar "refuseWith") (EVar "reason"))) (arm (PTuple (PCon "ViaClosed" (PVar "reason")) PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportClosed") (EVar "reason")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runExecutedVm") (EVar "paths")) (EVar "reporting")) (EVar "arguments")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "trees"))))) (arm (PTuple (PCon "ViaPackage") (PCon "Some" (PVar "pkg")) (PCon "Ok" (PVar "sources"))) () (ELet false (PVar "linked") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prepareLinkedVm") (EVar "pkg")) (EVar "sources")) (EVar "stdlibRoot")) (EVar "paths")) (EVar "outputs")) (EVar "runtime")) (EVar "facts")) (EVar "trees")) (EMatch (EVar "linked") (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuseWith") (EVar "reason"))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "counts"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportLinked") (EVar "counts")))) (ELam (PWild) (EApp (EApp (EApp (EVar "runPreparedReporting") (EVar "reporting")) (EVar "arguments")) (EVar "prepared")))))))) (arm (PTuple (PCon "ViaPackage") PWild PWild) () (EApp (EVar "Err") (ELit (LString "internal: the package applies but this binary has none"))))))))))))
(DTypeSig false "checkRuntimeExterns" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Reference")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "checkRuntimeExterns" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkRuntimeExterns" ((PVar "names") (PCons (PCon "RuntimeExtern" (PVar "name")) (PVar "rest"))) (EIf (EApp (EApp (EVar "M.has") (EVar "name")) (EVar "names")) (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EVar "rest")) (EApp (EVar "Err") (EBinOp "++" (ELit (LString "unsupported runtime extern: ")) (EVar "name")))))
(DFunDef false "checkRuntimeExterns" ((PVar "names") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "checkRuntimeExterns") (EVar "names")) (EVar "rest")))
