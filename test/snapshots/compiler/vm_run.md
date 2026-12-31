# META
source_lines=1248
stages=DESUGAR,MARK
# SOURCE
import support.path.{hostText, hostTextAt}
import frontend.source_sites.{stampModulePaths}
import backend.native_call_plan.{nativeCall}
import map as M
import driver.main_autoprint.{
  mainEntryKey, executedMainRequirement, factsForExecutedTrees,
  autoPrintPinName, asyncMainPinName, isDriverPin
}
import types.typecheck.{checkedFfiExternTypeNamesModules}
import types.tc_types.{DriveOutputs}
import types.program_facts.{withCheckedExternSources}
import types.capability_manifest.{EntryKey(..)}
import types.symbol_origins.{SymbolOrigins}
import backend.bc_emit.{
  NativeSiteEncoding(..), emitProgramObject, emitProgramObjectWithNatives,
  emitProgramObjectLinked
}
import backend.bc_emit_impls.{libraryImplFrames}
import backend.bc_native_exports.{
  classifyLibraryBindings, LibraryLinks(..), HeldInBytecode(..),
  libraryTypeNames, retainedProgram, selectNamedNatives, foreignNameSet,
  startsWithDigit
}
import backend.bc_object.{
  BytecodeObject, FunctionCode, Reference(..), SiteFile(..), decodeObject,
  encodeObject
}
import backend.bc_listing.{renderListing}
import backend.bc_validate.{validateObject}
import backend.emit_plan.{EmitPlan, buildEmitPlan, buildEmitPlanWithIdentity}
import backend.extern_requirements.{planExterns}
import backend.package_identity.{
  PackageIdentity(..), IdentityPlan(..), renderIdentityDefect, packageFileMark,
  withPlannedTypes
}
import backend.package_interface.{
  PackageInterface(..), missingExports, decodeInterfaceWithDigest,
  linkedRowsOfPackage, linkedInstancesOf
}
import tools.stdlib_fingerprint.{stdlibFingerprint}
import backend.package_plan.{
  planPackage, PackagePlan(..), PackageInstance(..), instanceRows, methodRows
}
import backend.emit_target.{Backend(..)}
import ir.dispatch_reach.{reachProgram}
import backend.extern_catalog.{runtimeDomain}
import frontend.ast.{Decl(..), Expr(..), Lit(..), externDecls, declBinderNames}
import types.program_facts.{ProgramFacts(..), withSymbolOrigins}
import types.private_mangle.{mangleUnitsEvFor, mangledName, MangledUnits(..)}
import types.capability_manifest.{ManifestRequirement}
import ir.core_ir_lower.{
  lowerProgramEmitChecked, lowerProgramEmitLinked, wholeProgramConfig
}
import ir.trap_sites.{indexTwinNames}
import ir.core_pass.{PassConfig, defaultPassConfig}
import ir.core_ir.{
  CProgram(..), CBind(..), CImplEntry(..), DeclFacts(..), originModule,
  isModuleMain, implOwner, entryKey, LinkedRows(..), LinkedInstance(..),
  extendLinkedBindings, extendLinkedInstances
}
import support.ordmap.{omKeys, omFromNames, omEmpty, omHasKey, omLookup}
import ir.dce.{dceFilter, valueRoots}
import bytes as B
import set as Elems
import string as S
import string.{join, replaceAll, stripPrefix}
import list.{partitionResults, unique, lookup, dropWhileEnd}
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

-- The checked inputs to bytecode compilation: the manifest
-- requirement and the id of its entry module, the desugared prelude, the
-- program's facts, and its core and module trees.
public export data VmCompileInput = VmCompileInput {
  inputRequirement : ManifestRequirement,
  inputOwner : String,
  inputRuntime : List Decl,
  inputFacts : ProgramFacts,
  inputCore : List Decl,
  inputModules : List (String, List Decl),
}

export
compilePreparedVm : VmCompileInput -> Result String (BytecodeObject, Int)
compilePreparedVm input = do
  let owner = input.inputOwner
  let program =
    lowerPreparedVm
      { wholeProgramConfig | interpreted = True }
      owner
      input.inputFacts
      input.inputCore
      input.inputModules
  let domain = runtimeDomain (externDecls input.inputRuntime)
  object <- mapErr
    display
    (emitProgramObject
      input.inputRequirement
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
  let MangledUnits { muCore = coreD, muModules = modulesD, muOrigins = origins } =
    mangleUnitsEvFor facts.pfSibling core modules
  let loweredFacts = withSymbolOrigins origins facts
  let declarations = coreD ++ flatMap snd modulesD
  reachedFrom
    owner
    declarations
    (lowerProgramEmitChecked config loweredFacts [] (dceFilter declarations))

-- The linked lowering of a program against the package rows [rows]: the
-- program's user modules whole and, of each unit of [libs], only its data,
-- interface, extern, alias and effect declarations and the pins the driver made
-- for this program (`driverPins`). No library function or impl body is read; a
-- reference to one resolves against [rows]. [core] and [modules] are the trees
-- after the mangle, and [facts] carry its symbol origins.
lowerUserVm : LinkedRows ->
  List String ->
  PassConfig ->
  String ->
  ProgramFacts ->
  List String ->
  List (String, List Decl) ->
  CProgram
lowerUserVm rows libs config owner facts pins units =
  let declarations =
    flatMap
      ((mid, decls) =>
        if elem mid libs then filter (libraryDeclaration pins) decls else decls)
      units
  reachedFrom
    owner
    declarations
    (lowerProgramEmitLinked rows config facts (dceFilter declarations))

-- [program] closed over what the entry module [owner]'s `main` and the
-- top-level values of [declarations] reach.
reachedFrom : String -> List Decl -> CProgram -> CProgram
reachedFrom owner declarations program =
  let (CProgram bindings _ _ _ _ sourceFacts) = program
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
  reachProgram (entries ++ initializers) program

-- Whether a library unit's declaration is lowered with the user modules: a
-- declaration with no body, or a clause or signature of a driver pin in [pins].
libraryDeclaration : List String -> Decl -> Bool
libraryDeclaration pins (DAttrib _ inner) = libraryDeclaration pins inner
libraryDeclaration _ (DData { ... }) = True
libraryDeclaration _ (DNewtype { ... }) = True
libraryDeclaration _ (DInterface { ... }) = True
libraryDeclaration _ (DExtern _) = True
libraryDeclaration _ (DTypeAlias { ... }) = True
libraryDeclaration _ (DEffect _ _ _ _ _ _) = True
libraryDeclaration pins (DFunDef _ name _ _ _ _) = elem name pins
libraryDeclaration pins (DTypeSig _ name _ _) = elem name pins
libraryDeclaration _ _ = False

-- The bindings of the units of [libs] in [units] the driver made for this
-- program (`autoPrintPinName`, `asyncMainPinName`): copies of library code
-- whose references the package rows answer, lowered with the user modules.
driverPins : List String -> List (String, List Decl) -> List String
driverPins libs units =
  flatMap
    ((mid, decls) =>
      if elem mid libs then
        let names = flatMap declBinderNames decls
        filter
          (name => elem name names)
          (map (mangledName mid) [autoPrintPinName, asyncMainPinName])
      else
        [])
    units

-- The declarations [decls] of unit [mid] as the user-only lowering has them
-- mangled. A unit of [libs] keeps every top-level name, export and impl head,
-- which is all the rename maps and the symbol origins read, but no function
-- clause other than a driver pin's, no impl method and no test or property
-- keeps its body: `lowerUserVm` drops those declarations unread.
bodilessIn : List String -> String -> List Decl -> List Decl
bodilessIn libs mid decls = if elem mid libs then map bodiless decls else decls

bodiless : Decl -> Decl
bodiless (DAttrib attrs inner) = DAttrib attrs (bodiless inner)
bodiless (d@(DFunDef pub name pats _ loc binder)) =
  if isDriverPin name then d else DFunDef pub name pats droppedBody loc binder
bodiless (d@(DImpl {})) = DImpl { d | methods = [] }
bodiless (DTest pub name loc _) = DTest pub name loc droppedBody
bodiless (DProp pub name params loc _) = DProp pub name params loc droppedBody
-- Every other declaration is kept whole: none has a body the linked lowering
-- drops, and naming its import form would make this module an import reader.
-- lint-disable-next-line rule-walker-wildcard
bodiless d = d

droppedBody : Expr
droppedBody = ELit (LInt 0)

-- A program whose `main` is a scalar: its object, the function to call, and the index of
-- the result's representation in `valueKinds`.
public export data ScalarProgram = ScalarProgram {
  object : BytecodeObject,
  entry : Int,
  kind : Int,
}

export
runScalarObject : ScalarProgram -> <IO> Result String String
runScalarObject = runScalarWithArgs []

runScalarWithArgs : List String -> ScalarProgram -> <IO> Result String String
runScalarWithArgs arguments (ScalarProgram object entry kind) = do
  bytes <- runtimeObjectBytes object
  program <- vmLoadObject (B.lendByteBlockUnsafe bytes) arguments
  vmRunScalar program entry kind

runtimeObjectBytes : BytecodeObject -> Result String B.Bytes
runtimeObjectBytes object = do
  _ <- checkRuntimeExterns object.references
  mapErr display (encodeObject object)

-- The checked program a verb hands the VM: the files the loader read each module
-- from, the drive's outputs, the desugared prelude, the program's facts and its
-- executed trees (the core declarations and the user modules).
public export data RunProgram = RunProgram {
  paths : List (String, String),
  outputs : DriveOutputs,
  runtime : List Decl,
  facts : ProgramFacts,
  core : List Decl,
  modules : List (String, List Decl),
}

public export data PreparedVm = PreparedVm { entry : Int, bytes : B.Bytes }

export
prepareExecutedVm : RunProgram -> Result String PreparedVm
prepareExecutedVm checked = do
  let (modules, executedFacts, owner) =
    executedUnits
      checked.paths
      checked.outputs
      checked.facts
      checked.core
      checked.modules
  (object, entry) <- compilePreparedVm VmCompileInput {
    inputRequirement = executedMainRequirement modules,
    inputOwner = owner,
    inputRuntime = checked.runtime,
    inputFacts = executedFacts,
    inputCore = checked.core,
    inputModules = modules,
  }
  bytes <- runtimeObjectBytes object
  Ok (PreparedVm entry bytes)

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
-- left in its object (always 0 for an accepted program), the library
-- bindings that stay in bytecode, by class (`LibraryLinks`), how it was lowered
-- and how many drives its trees took (2 when a served drive's program went down
-- the whole path, `prepareServedVm`).
public export data LinkCounts = LinkCounts {
  linked : Int,
  instances : Int,
  libraryFrames : Int,
  held : HeldInBytecode,
  lowering : LinkLowering,
  drives : Int,
}

-- How a linked program was lowered: its user modules only (`lowerUserVm`), or
-- the whole program for the named class of `wholeLoweringClass`.
public export data LinkLowering =
  | LoweredUser
  | LoweredWhole String
  deriving (Eq, Debug)

-- The word the link report gives a lowering: `user`, or `whole:<class>`.
impl Display LinkLowering where
  display LoweredUser = "user"
  display (LoweredWhole reason) = "whole:\{reason}"

-- An externally supplied package interface is checked against independently
-- lowered source declarations, including the physical arity of each used export.
export
prepareExternalVm : (String, PackageInterface) ->
  String ->
  String ->
  RunProgram ->
  Result String (PreparedVm, LinkCounts)
prepareExternalVm (digest, pkg) fingerprint stdlibRoot checked = do
  _ <- refuseOtherSources pkg fingerprint
  linkWhole "external" digest pkg stdlibRoot checked

-- The embedded package has already been checked against the loaded sources.
prepareFullVm : String ->
  PackageInterface ->
  String ->
  RunProgram ->
  Result String (PreparedVm, LinkCounts)
prepareFullVm digest pkg stdlibRoot checked =
  match lowerUserOnly stdlibRoot pkg checked
    Ok lowered => linkLowered digest pkg stdlibRoot lowered
    Err reason => linkWhole reason digest pkg stdlibRoot checked

-- The stdlib modules of a program whose drive served them from their interface
-- files (`tools.run_drive.runDriveFor`): the owned modules' stamped declarations
-- from the same drive, which stand in for the trees a served module does not
-- contribute, and a full drive of the same program, for a lowering that reads
-- every module's elaborated tree.
public export data ServedStdlib = ServedStdlib {
  stampedModules : List (String, List Decl),
  fullDrive : Unit -> <IO> Result String RunProgram,
}

-- `prepareFullVm` for a program whose drive served its stdlib modules. Only
-- the user-only lowering can take it, as it reads no library body; a program
-- `wholeLoweringClass` sends down the whole path is driven again in full first,
-- and its counts say so (`drives`).
prepareServedVm : String ->
  PackageInterface ->
  String ->
  ServedStdlib ->
  RunProgram ->
  <IO> Result String (PreparedVm, LinkCounts)
prepareServedVm digest pkg stdlibRoot served checked =
  match lowerUserOnly stdlibRoot pkg (withServedDeclarations served checked)
    Ok lowered => linkLowered digest pkg stdlibRoot lowered
    Err reason => do
      full <- served.fullDrive ()
      (prepared, counts) <- linkWhole reason digest pkg stdlibRoot full
      Ok (prepared, { counts | drives = 2 })

-- Only an absent stdlib tree takes declarations from the drive's stamped rows.
-- Its function and impl bodies are discarded before user-only lowering.
withServedDeclarations : ServedStdlib -> RunProgram -> RunProgram
withServedDeclarations served checked =
  let byModule = M.fromList served.stampedModules
  let declared (mid, decls) = match decls
    [] => (mid, map bodiless (optionOr [] (M.get mid byModule)))
    _ => (mid, decls)
  { checked | modules = map declared checked.modules }

-- A program lowered user-only: what its object is prepared from beside the
-- lowered program, and the driver pins it holds in bytecode.
data UserLowered = UserLowered {
  loweredUnit : LinkedUnits,
  loweredPins : List String,
  loweredProgram : CProgram,
  loweredForeign : Elems.Set String,
}

-- [checked]'s user modules lowered alone (`lowerUserVm`), or the class
-- `wholeLoweringClass` names when the program cannot be linked so.
lowerUserOnly : String ->
  PackageInterface ->
  RunProgram ->
  Result String UserLowered
lowerUserOnly stdlibRoot pkg checked =
  let (modules, executedFacts, owner) =
    executedUnits
      checked.paths
      checked.outputs
      checked.facts
      checked.core
      checked.modules
  let libs = pkg.modules
  let MangledUnits { muCore = coreD, muModules = modulesD, muOrigins = origins } =
    mangleUnitsEvFor
      executedFacts.pfSibling
      (bodilessIn libs "core" checked.core)
      (map ((mid, decls) => (mid, bodilessIn libs mid decls)) modules)
  let units = ("core", coreD) :: modulesD
  let pins = driverPins libs units
  let program =
    lowerUserVm
      (linkedRowsOfPackage stdlibRoot pkg)
      libs
      userConfig
      owner
      (withSymbolOrigins origins executedFacts)
      pins
      units
  let unit = LinkedUnits {
    unitRuntime = checked.runtime,
    unitModules = modules,
    unitOwner = owner,
  }
  let named = foreignNameSet program
  match wholeLoweringClass pkg pins units origins program named
    None => Ok UserLowered {
      loweredUnit = unit,
      loweredPins = pins,
      loweredProgram = program,
      loweredForeign = named,
    }
    Some reason => Err reason

-- The object of the whole [checked] program for the whole-path class [reason].
linkWhole : String ->
  String ->
  PackageInterface ->
  String ->
  RunProgram ->
  Result String (PreparedVm, LinkCounts)
linkWhole reason digest pkg stdlibRoot checked =
  let (modules, executedFacts, owner) =
    executedUnits
      checked.paths
      checked.outputs
      checked.facts
      checked.core
      checked.modules
  linkWholeProgram
    reason
    digest
    pkg
    stdlibRoot
    LinkedUnits {
      unitRuntime = checked.runtime,
      unitModules = modules,
      unitOwner = owner,
    }
    (lowerPreparedVm linkedConfig owner executedFacts checked.core modules)

-- What a linked object is prepared from beside its lowered program: the
-- desugared prelude, the stamped modules and the id of the entry module.
data LinkedUnits = LinkedUnits {
  unitRuntime : List Decl,
  unitModules : List (String, List Decl),
  unitOwner : String,
}

-- The pass config of both linked lowerings: the index twins stay out of the
-- inliner, so a site argument reaches the native twin directly.
linkedConfig : PassConfig
linkedConfig = { defaultPassConfig | noInline = indexTwinNames }

-- `linkedConfig` for a lowering that holds no library body: every function its
-- inliner reads is one the program runs as bytecode. The whole lowering reads
-- the library's bodies too, and a call of one is a reference to the package's
-- row, which the link checks; it keeps `linkedConfig`.
userConfig : PassConfig
userConfig = { linkedConfig | interpreted = True }

-- Why a program `lowerUserVm` lowered against [pkg] cannot be linked so, by
-- rule; None when it can. `synthesized`: a library unit holds a digit-named
-- binding that is not a driver pin. `kept`: the program names a library
-- module's `main`, which no package row serves (`acceptedShape` refuses an
-- entry point). `missing`: the program names a library function, value or
-- instance the package has no row for. [units] are the mangled trees and
-- [origins] their symbol origins.
wholeLoweringClass : PackageInterface ->
  List String ->
  List (String, List Decl) ->
  SymbolOrigins ->
  CProgram ->
  Elems.Set String ->
  Option String
wholeLoweringClass pkg pins units origins program named =
  let libs = pkg.modules
  let libraryUnits = filter ((mid, _) => elem mid libs) units
  let unpinned =
    flatMap
      ((mid, decls) =>
        filter
          (name =>
            not (elem name pins)
              && startsWithDigit
                (optionOr name (stripPrefix (mangledName mid "") name)))
          (flatMap declBinderNames decls))
      libraryUnits
  let (CProgram _ _ _ impls _ facts) = program
  let rowNames = facts.factLinked.linkedTables.ltArities
  let keptMains = filter (mid => Elems.has (mangledName mid "main") named) libs
  let unlinkedFunctions =
    filter
      (name => Elems.has name named && not (omHasKey name rowNames))
      (flatMap (unit => flatMap declBinderNames (snd unit)) libraryUnits)
  let ownKeys = Elems.fromList (map entryKey impls)
  let packageKeys =
    Elems.fromList (map ((row : PackageInstance) => row.key) pkg.plan.instances)
  let unlinkedInstances =
    filter
      (key =>
        Elems.has key named
          && not (Elems.has key ownKeys)
          && not (Elems.has key packageKeys)
          && (match omLookup key (origins : SymbolOrigins).impls
            Some mid => elem mid libs
            None => False))
      (omKeys (origins : SymbolOrigins).impls)
  if not (isEmpty unpinned) then
    Some "synthesized"
  else if not (isEmpty keptMains) then
    Some "kept"
  else if not (isEmpty unlinkedFunctions && isEmpty unlinkedInstances) then
    Some "missing"
  else
    None

-- A session input's object with what the input adds to the lowering of the
-- inputs after it: the instances it defines, as the rows they link them by,
-- and the session's type identities once the input's own types have theirs.
public export data SessionObject = SessionObject {
  object : BytecodeObject,
  instances : List LinkedInstance,
  identity : PackageIdentity,
}

-- A session object keeps every definition of its current input, including a
-- function that no expression has called yet. Earlier session modules supply
-- names to the mangle, their type and interface declarations to the lowering,
-- and their values and instances to the VM through their linked rows. The
-- identity is the one an earlier input of the session returned, or None for
-- the package's own.
-- Applying this to a root and link verdict prepares the shared package tables.
export
compileSessionObject : String ->
  LinkVerdict ->
  LinkedRows ->
  Option PackageIdentity ->
  VmCompileInput ->
  Result String SessionObject
compileSessionObject root link =
  let compiler = do
    _ <- link.linkApplicable
    (digest, pkg) <- match link.linkPackage
      Some package => Ok package
      None => Err "the VM session requires its standard library package"
    Ok
      (compileSessionWith
        root
        digest
        pkg
        (omFromNames pkg.modules omEmpty)
        (linkedRowsOfPackage root pkg))
  session known input => do
    emit <- compiler
    emit session known input

nativeSiteEncoding : PackageInterface -> NativeSiteEncoding
nativeSiteEncoding pkg = if pkg.nativeRanges then ObjectRanges else PackedStarts

compileSessionWith : String ->
  String ->
  PackageInterface ->
  M.Map String Unit ->
  LinkedRows ->
  LinkedRows ->
  Option PackageIdentity ->
  VmCompileInput ->
  Result String SessionObject
compileSessionWith root digest pkg libs lib session known input = do
  let rows =
    extendLinkedInstances
      (extendLinkedBindings lib session.linkedBindings)
      session.linkedInstances
  let MangledUnits { muCore = coreD, muModules = renamed, muOrigins = origins } =
    mangleUnitsEvFor
      input.inputFacts.pfSibling
      (map bodiless input.inputCore)
      (map
        ((mid, decls) =>
          (mid, if mid == input.inputOwner then decls else map bodiless decls))
        input.inputModules)
  current <- match lookup input.inputOwner renamed
    Some decls => Ok decls
    None => Err "the checked session input has no module"
  -- A library module and an earlier input of the session each give their
  -- declarations with no body: the rows answer for everything else of theirs.
  let heads =
    flatMap
      ((mid, decls) =>
        if mid == input.inputOwner then
          []
        else
          filter (libraryDeclaration []) decls)
      (("core", coreD) :: renamed)
  let declarations = heads ++ current
  let lowered =
    lowerProgramEmitLinked
      rows
      userConfig
      (withSymbolOrigins origins input.inputFacts)
      declarations
  let named = foreignNameSet lowered
  let program = withNamedInstances named lowered
  let (CProgram _ _ _ _ _ facts) = program
  let domain = runtimeDomain (externDecls input.inputRuntime)
  let base = optionOr pkg.identity known
  let plan = buildEmitPlanWithIdentity VmBackend domain base program
  identity <- linkedIdentity [] pkg plan program
  emitted <- mapErr
    display
    (emitProgramObjectLinked
      (nativeSiteEncoding pkg)
      (selectNamedNatives facts.factLinked named)
      input.inputRequirement
      input.inputOwner
      program
      plan)
  _ <- checkRuntimeExterns emitted.references
  object <- linkedObject
    digest
    pkg
    root
    (filter (mid => omHasKey mid libs) (map fst input.inputModules))
    plan
    identity
    emitted
  Ok SessionObject {
    object = object,
    instances = definedInstances input.inputOwner plan program,
    identity = withPlannedTypes base identity,
  }

-- The instances the impls of [owner] define in [program], as the rows a later
-- input of the session links them by.
definedInstances : String -> EmitPlan -> CProgram -> List LinkedInstance
definedInstances owner plan (CProgram _ _ _ impls _ facts) =
  linkedInstancesOf
    (filter
      ((row : PackageInstance) => row.owner == owner)
      (instanceRows plan facts))
    (methodRows impls)

-- The object of the user-only lowering: each library function and value it
-- names is a native reference to its package row, each library instance it
-- names is imported, and the driver pins in [pins] are its only library
-- bindings in bytecode.
linkLowered : String ->
  PackageInterface ->
  String ->
  UserLowered ->
  Result String (PreparedVm, LinkCounts)
linkLowered digest pkg stdlibRoot (UserLowered unit pins lowered named) = do
  let program = withNamedInstances named lowered
  let (CProgram binds _ _ _ _ facts) = program
  let domain = runtimeDomain (externDecls unit.unitRuntime)
  let plan = buildEmitPlanWithIdentity VmBackend domain pkg.identity program
  identity <- linkedIdentity [] pkg plan program
  let natives = selectNamedNatives facts.factLinked named
  emitted <- mapErr
    display
    (emitProgramObjectLinked
      (nativeSiteEncoding pkg)
      natives
      (executedMainRequirement unit.unitModules)
      unit.unitOwner
      program
      plan)
  prepared <- finishLinked
    digest
    pkg
    stdlibRoot
    unit
    plan
    identity
    program
    emitted
  Ok (
    prepared,
    LinkCounts {
      linked = length natives,
      instances = length facts.factLinked.linkedInstances,
      libraryFrames = 0,
      held = HeldInBytecode {
        synthesized = count ((CBind name _ _ _) => elem name pins) binds,
        specialised = 0,
        lifted = 0,
        dead = 0,
        kept = 0,
      },
      lowering = LoweredUser,
      drives = 1,
    },
  )

-- [program] with only the linked instances it names, so the object imports
-- those and no other.
withNamedInstances : Elems.Set String -> CProgram -> CProgram
withNamedInstances named (CProgram binds ctors ctorTypes impls externs facts) =
  let linked = facts.factLinked
  CProgram binds ctors ctorTypes impls externs { facts |
    factLinked = { linked |
      linkedInstances =
        filter
          ((row : LinkedInstance) => Elems.has row.liKey named)
          linked.linkedInstances,
    },
  }

-- The object of the whole [program], lowered with every library body it
-- reaches: each library binding the package exports is linked by reference
-- and every other one is classified (`classifyLibraryBindings`), each library
-- instance its impls need is imported, and the counts name [reason].
linkWholeProgram : String ->
  String ->
  PackageInterface ->
  String ->
  LinkedUnits ->
  CProgram ->
  Result String (PreparedVm, LinkCounts)
linkWholeProgram reason digest pkg stdlibRoot unit program = do
  let domain = runtimeDomain (externDecls unit.unitRuntime)
  let libs = pkg.modules
  let links =
    classifyLibraryBindings libs (row => missingExports pkg [row]) program
  planned <- mapErr
    (join "; ")
    (planPackage (buildEmitPlan LlvmBackend domain program) program)
  let importedKeys = linkInstances pkg planned program
  let wholePlan =
    buildEmitPlanWithIdentity VmBackend domain pkg.identity program
  let retained = retainedProgram links.natives links.deadNames program
  let plan = { wholePlan |
    externRequirements = planExterns VmBackend domain retained,
  }
  identity <- linkedIdentity
    (links.refused
      ++ (match importedKeys
        Err messages => messages
        Ok _ => []))
    pkg
    plan
    program
  imported <- mapErr (join "; ") importedKeys
  emitted <- mapErr
    display
    (emitProgramObjectWithNatives
      (nativeSiteEncoding pkg)
      links.natives
      imported
      (executedMainRequirement unit.unitModules)
      unit.unitOwner
      retained
      plan)
  let frames = libraryImplFrames libs program emitted
  _ <- if frames == 0 then
    Ok ()
  else
    Err "the object holds \{frames} library impl frames"
  prepared <- finishLinked
    digest
    pkg
    stdlibRoot
    unit
    plan
    identity
    program
    emitted
  Ok (
    prepared,
    LinkCounts {
      linked = length links.natives,
      instances = length imported,
      libraryFrames = frames,
      held = links.held,
      lowering = LoweredWhole reason,
      drives = 1,
    },
  )

-- The program's planned identity, or the refusal naming each of [refusals],
-- each identity defect and each library type of [program] the package never
-- numbered.
linkedIdentity : List String ->
  PackageInterface ->
  EmitPlan ->
  CProgram ->
  Result String IdentityPlan
linkedIdentity refusals pkg plan program = do
  let identityDefects = match plan.identity
    Ok _ => []
    Err defects => map renderIdentityDefect defects
  _ <- refuseUnlinked
    (refusals
      ++ identityDefects
      ++ map
        (ty => "library type \{ty} has no identity in the package")
        (filter
          (ty => not (omHasKey ty pkg.identity.types))
          (libraryTypeNames pkg.modules program)))
  mapErr
    (_ => "internal: the refusals gate passed an invalid planned identity")
    plan.identity

refuseUnlinked : List String -> Result String Unit
refuseUnlinked [] = Ok ()
refuseUnlinked refusals =
  Err
    "the program does not link against the package:\n  \{join "\n  " refusals}"

-- [emitted] as the loader takes it: naming the package's digest, the library
-- modules the program loads in its initialisation order and the files of the
-- package and the program, validated, with its entry.
finishLinked : String ->
  PackageInterface ->
  String ->
  LinkedUnits ->
  EmitPlan ->
  IdentityPlan ->
  CProgram ->
  BytecodeObject ->
  Result String PreparedVm
finishLinked digest pkg stdlibRoot unit plan identity program emitted = do
  object <- linkedObject
    digest
    pkg
    stdlibRoot
    (map fst unit.unitModules)
    plan
    identity
    emitted
  let (CProgram _ _ _ _ _ declared) = program
  entry <- entryIndex unit.unitOwner declared object.functions
  bytes <- runtimeObjectBytes object
  Ok (PreparedVm entry bytes)

linkedObject : String ->
  PackageInterface ->
  String ->
  List String ->
  EmitPlan ->
  IdentityPlan ->
  BytecodeObject ->
  Result String BytecodeObject
linkedObject digest pkg stdlibRoot modules plan identity emitted = do
  let object = { emitted |
    package = Some digest,
    needs =
      needsInProgramOrder
        pkg.modules
        (map (row => row.module) plan.globalInit.moduleOrder)
        ("core" :: modules),
    siteFiles = linkedSiteFiles stdlibRoot pkg.identity identity,
  }
  _ <- mapErr display (validateObject object)
  Ok object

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

-- The program's library declarations are read from the stdlib sources that
-- hash to [fingerprint]; constructor ordinals and layouts are derived from them
-- again here, so a package built from other sources would disagree with the
-- program with no row to show it.
refuseOtherSources : PackageInterface -> String -> Result String Unit
refuseOtherSources pkg fingerprint =
  if pkg.identity.fingerprint == fingerprint then
    Ok ()
  else
    Err
      "the package was built from other stdlib sources than the program is lowered against: package fingerprint \{pkg.identity.fingerprint}, sources fingerprint \{fingerprint}"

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
runPreparedReporting : Option VmReportSpec ->
  List String ->
  PreparedVm ->
  <IO> Result String Unit
runPreparedReporting None arguments prepared = runPreparedVm arguments prepared
runPreparedReporting (Some spec) arguments prepared =
  let report = prepareVmReport spec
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
--
-- A plan places only the modules its drive typechecked. When a library module
-- is checked from source and the modules it imports are served from their
-- interface files, the plan places the importer alone, and putting it first
-- would run its initialiser before theirs. The package's order is an
-- initialisation order of every library module, so an unplaced module that
-- precedes a placed one in it may be one the placed module reads: the whole
-- list then takes the package's order.
export
needsInProgramOrder : List String -> List String -> List String -> List String
needsInProgramOrder libs programOrder loaded =
  let wanted = names => filter (m => elem m libs && elem m loaded) names
  let placed = unique (wanted programOrder)
  let isPlaced m = elem m placed
  let packaged = wanted libs
  let throughLastPlaced = dropWhileEnd (m => not (isPlaced m)) packaged
  if all isPlaced throughLastPlaced then
    placed ++ filter (m => not (isPlaced m)) packaged
  else
    packaged

-- Auto uses an applicable package. Require refuses a run that would need a
-- closed object. Closed embeds all program and library code in bytecode.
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
-- the stdlib sources the program is lowered from ([fingerprint]). `Err` names
-- the reason it does not apply.
export
packageApplies : Option PackageInterface -> String -> Result String Unit
packageApplies None _ = Err "this binary carries no package"
packageApplies (Some pkg) fingerprint = refuseOtherSources pkg fingerprint

-- The path a program takes: against the package, as the closed object (with
-- the reason the package was not used) or not at all.
public export data VmPath =
  | ViaPackage
  | ViaClosed String
  | Refused String
  deriving (Eq, Debug)

-- Older native packages have only source starts. They can still execute a
-- text run; a structured report needs the complete range for every trap.
export
vmPathFor : Bool -> LinkVerdict -> VmPath
vmPathFor reporting verdict =
  let applies = do
    _ <- verdict.linkApplicable
    match verdict.linkPackage
      Some (_, pkg) if reporting && not pkg.nativeRanges =>
        Err "the native package has no full source ranges for --json"
      _ => Ok ()
  match (verdict.linkPolicy, applies)
    (LinkClosed, _) => ViaClosed "MEDAKA_VM_LINK=closed"
    (_, Ok _) => ViaPackage
    (LinkRequire, Err reason) =>
      Refused "MEDAKA_VM_LINK=require: the package does not apply: \{reason}"
    (LinkAuto, Err reason) => ViaClosed reason

-- What `MEDAKA_VM_LINK_REPORT` is told about one run: the counts of a program
-- linked against the package, or why it ran closed or was refused.
public export data LinkReport =
  | ReportLinked LinkCounts
  | ReportClosed String
  | ReportRefused String

-- The one line `MEDAKA_VM_LINK_REPORT` receives. A linked line ends with how
-- the program was lowered: `lowered=user`, or `lowered=whole:<class>`, and
-- then `drives=2` when the program was driven a second time.
export
linkReportLine : LinkReport -> String
linkReportLine (ReportLinked counts) =
  linkReportCounts "linked" counts.linked counts.instances counts.libraryFrames
    ++ " lowered=\{display counts.lowering}"
    ++ (if counts.drives > 1 then " drives=\{counts.drives}" else "")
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
      "MEDAKA_VM_LINK_REPORT=\{file}: cannot write the link report: \{hostTextAt file reason}")
    (writeFile file line)

-- Writes the listing of the program a run prepared to the file
-- `MEDAKA_VM_LISTING` names, and nothing when it is unset or empty. The
-- listing is of the object the VM is about to load, so a linked run lists the
-- program's own functions and names the package's by reference.
writeListing : PreparedVm -> <IO> Result String Unit
writeListing prepared = match getEnv "MEDAKA_VM_LISTING"
  None => Ok ()
  Some "" => Ok ()
  Some file => do
    object <- mapErr
      (fault =>
        "MEDAKA_VM_LISTING=\{file}: the prepared object does not decode: \{fault}")
      (decodeObject prepared.bytes)
    mapErr
      (reason =>
        "MEDAKA_VM_LISTING=\{file}: cannot write the listing: \{hostTextAt file reason}")
      (writeFile file (renderListing object))

-- The package interface linked into this binary, or None when it links none.
binaryPackage : Unit -> <IO> Result String (Option (String, PackageInterface))
binaryPackage _ = match vmPackageInterface ()
  None => Ok None
  Some text => match decodeInterfaceWithDigest text
    Ok pkg => Ok (Some pkg)
    Err reason =>
      Err
        "the package interface linked into this binary does not decode: \{reason}"

-- The fingerprint of the stdlib under [stdlibRoot], read as the CLI read it.
sourcesFingerprint : String -> <FileRead> Result String String
sourcesFingerprint stdlibRoot = do
  rsrc <- mapErr hostText (readFile "\{stdlibRoot}/runtime.mdk")
  csrc <- mapErr hostText (readFile "\{stdlibRoot}/core.mdk")
  stdlibFingerprint stdlibRoot rsrc csrc

-- The verified interface digest travels with its package to the bytecode object.
public export data LinkVerdict = LinkVerdict {
  linkPolicy : VmLinkPolicy,
  linkPackage : Option (String, PackageInterface),
  linkApplicable : Result String Unit,
}

-- The package records the sources its native code was built from. When the
-- source tree matches the binary stamp, check those rows against the texts
-- the loader actually parsed. Otherwise retain the whole-stdlib comparison.
checkPackageSources : PackageInterface ->
  String ->
  Option (List (String, String)) ->
  <FileRead> Result String Unit
checkPackageSources pkg _ (Some rows) =
  let built = M.fromList pkg.sourceDigests
  match find ((mid, digest) => M.get mid built /= Some digest) rows
    None => Ok ()
    Some (mid, _) =>
      Err
        "the package was built from other stdlib sources than the program is lowered against: source digest of \{mid} differs"
checkPackageSources pkg root None = do
  sources <- mapErr
    (reason => "cannot fingerprint the stdlib under \{root}: \{reason}")
    (sourcesFingerprint root)
  refuseOtherSources pkg sources

-- Eval and a closed VM never request source digests or decode the package.
export
vmLinkVerdict : String ->
  (Unit -> <IO> Option (List (String, String))) ->
  <IO, FileRead> Result String LinkVerdict
vmLinkVerdict stdlibRoot loaded = do
  policy <- vmLinkPolicy ()
  package <- if policy == LinkClosed then Ok None else binaryPackage ()
  let applicable = match package
    None => packageApplies None ""
    Some (_, pkg) => checkPackageSources pkg stdlibRoot (loaded ())
  Ok LinkVerdict {
    linkPolicy = policy,
    linkPackage = package,
    linkApplicable = applicable,
  }

-- A test probe prepares once and executes its sections in separate processes.
-- Its package selection and link report must agree with an ordinary VM run.
export
prepareRunVm : String ->
  Result String LinkVerdict ->
  Option ServedStdlib ->
  RunProgram ->
  Bool ->
  <IO, FileRead> Result String PreparedVm
prepareRunVm stdlibRoot link served checked reporting = do
  verdict <- link
  match (
    vmPathFor reporting verdict,
    verdict.linkPackage,
  )
    (Refused reason, _) => refuseWith reason
    (ViaClosed reason, _) => do
      _ <- writeLinkReport (ReportClosed reason)
      prepared <- prepareExecutedVm checked
      _ <- writeListing prepared
      Ok prepared
    (ViaPackage, Some (digest, pkg)) =>
      let prepared = match served
        Some stdlib => prepareServedVm digest pkg stdlibRoot stdlib checked
        None => prepareFullVm digest pkg stdlibRoot checked
      match prepared
        Err reason => refuseWith reason
        Ok (prepared, counts) => do
          _ <- writeLinkReport (ReportLinked counts)
          _ <- writeListing prepared
          Ok prepared
    (ViaPackage, None) =>
      Err "internal: the package applies but this binary has none"

checkRuntimeExterns : List Reference -> Result String Unit
checkRuntimeExterns [] = Ok ()
checkRuntimeExterns ((RuntimeExtern name) :: rest) = do
  call <- mapErr display (nativeCall name)
  match call
    None => Err ("unsupported runtime extern: " ++ name)
    Some _ => checkRuntimeExterns rest
checkRuntimeExterns (_ :: rest) = checkRuntimeExterns rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("frontend" "source_sites") ((mem "stampModulePaths" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "nativeCall" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "mainEntryKey" false) (mem "executedMainRequirement" false) (mem "factsForExecutedTrees" false) (mem "autoPrintPinName" false) (mem "asyncMainPinName" false) (mem "isDriverPin" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkedFfiExternTypeNamesModules" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "withCheckedExternSources" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigins" false))))
(DUse false (UseGroup ("backend" "bc_emit") ((mem "NativeSiteEncoding" true) (mem "emitProgramObject" false) (mem "emitProgramObjectWithNatives" false) (mem "emitProgramObjectLinked" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "libraryImplFrames" false))))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "classifyLibraryBindings" false) (mem "LibraryLinks" true) (mem "HeldInBytecode" true) (mem "libraryTypeNames" false) (mem "retainedProgram" false) (mem "selectNamedNatives" false) (mem "foreignNameSet" false) (mem "startsWithDigit" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "SiteFile" true) (mem "decodeObject" false) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "bc_listing") ((mem "renderListing" false))))
(DUse false (UseGroup ("backend" "bc_validate") ((mem "validateObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "planExterns" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true) (mem "IdentityPlan" true) (mem "renderIdentityDefect" false) (mem "packageFileMark" false) (mem "withPlannedTypes" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "PackageInterface" true) (mem "missingExports" false) (mem "decodeInterfaceWithDigest" false) (mem "linkedRowsOfPackage" false) (mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("tools" "stdlib_fingerprint") ((mem "stdlibFingerprint" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "planPackage" false) (mem "PackagePlan" true) (mem "PackageInstance" true) (mem "instanceRows" false) (mem "methodRows" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("ir" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "externDecls" false) (mem "declBinderNames" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false) (mem "mangledName" false) (mem "MangledUnits" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "lowerProgramEmitLinked" false) (mem "wholeProgramConfig" false))))
(DUse false (UseGroup ("ir" "trap_sites") ((mem "indexTwinNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false) (mem "defaultPassConfig" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "DeclFacts" true) (mem "originModule" false) (mem "isModuleMain" false) (mem "implOwner" false) (mem "entryKey" false) (mem "LinkedRows" true) (mem "LinkedInstance" true) (mem "extendLinkedBindings" false) (mem "extendLinkedInstances" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("set") "Elems"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "replaceAll" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("list") ((mem "partitionResults" false) (mem "unique" false) (mem "lookup" false) (mem "dropWhileEnd" false))))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" false) (mem "prepareVmReport" false))))
(DTypeSig true "entryIndex" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "FunctionCode")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "entryIndex" ((PVar "owner") (PVar "facts") (PVar "functions")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PCon "None")) (EApp (EVar "Err") (ELit (LString "VM object has no main entry")))) (clause (PWild (PList) (PCon "Some" (PVar "index"))) (EApp (EVar "Ok") (EVar "index"))) (clause ((PVar "index") (PCons (PVar "entry") (PVar "rest")) (PVar "found")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "owner"))) (EMatch (EVar "found") (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "VM object has ambiguous main origins")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "Some") (EVar "index"))))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")) (EVar "found")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "functions")) (EVar "None"))))
(DData Public "VmCompileInput" () ((variant "VmCompileInput" (ConNamed (field "inputRequirement" (TyCon "ManifestRequirement")) (field "inputOwner" (TyCon "String")) (field "inputRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "inputFacts" (TyCon "ProgramFacts")) (field "inputCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "inputModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DTypeSig true "compilePreparedVm" (TyFun (TyCon "VmCompileInput") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int")))))
(DFunDef false "compilePreparedVm" ((PVar "input")) (ELet false (PVar "owner") (EFieldAccess (EVar "input") "inputOwner") (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (ERecordUpdate (EVar "wholeProgramConfig") ((fa "interpreted" (EVar "True"))))) (EVar "owner")) (EFieldAccess (EVar "input") "inputFacts")) (EFieldAccess (EVar "input") "inputCore")) (EFieldAccess (EVar "input") "inputModules")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EFieldAccess (EVar "input") "inputRuntime"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EApp (EVar "emitProgramObject") (EFieldAccess (EVar "input") "inputRequirement")) (EVar "owner")) (EVar "program")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "VmBackend")) (EVar "domain")) (EVar "program"))))) (ELam ((PVar "object")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry"))))))))))))
(DTypeSig true "lowerPreparedVm" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "CProgram")))))))
(DFunDef false "lowerPreparedVm" ((PVar "config") (PVar "owner") (PVar "facts") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PRec "MangledUnits" ((rf "muCore" (PVar "coreD")) (rf "muModules" (PVar "modulesD")) (rf "muOrigins" (PVar "origins"))) false) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "core")) (EVar "modules"))) (DoLet false false (PVar "loweredFacts") (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EVar "facts"))) (DoLet false false (PVar "declarations") (EBinOp "++" (EVar "coreD") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modulesD")))) (DoExpr (EApp (EApp (EApp (EVar "reachedFrom") (EVar "owner")) (EVar "declarations")) (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "loweredFacts")) (EListLit)) (EApp (EVar "dceFilter") (EVar "declarations")))))))
(DTypeSig false "lowerUserVm" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "CProgram")))))))))
(DFunDef false "lowerUserVm" ((PVar "rows") (PVar "libs") (PVar "config") (PVar "owner") (PVar "facts") (PVar "pins") (PVar "units")) (EBlock (DoLet false false (PVar "declarations") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EApp (EApp (EVar "elem") (EVar "mid")) (EVar "libs")) (EApp (EApp (EVar "filter") (EApp (EVar "libraryDeclaration") (EVar "pins"))) (EVar "decls")) (EVar "decls")))) (EVar "units"))) (DoExpr (EApp (EApp (EApp (EVar "reachedFrom") (EVar "owner")) (EVar "declarations")) (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitLinked") (EVar "rows")) (EVar "config")) (EVar "facts")) (EApp (EVar "dceFilter") (EVar "declarations")))))))
(DTypeSig false "reachedFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "reachedFrom" ((PVar "owner") (PVar "declarations") (PVar "program")) (EBlock (DoLet false false (PCon "CProgram" (PVar "bindings") PWild PWild PWild PWild (PVar "sourceFacts")) (EVar "program")) (DoLet false false (PVar "entries") (EApp (EApp (EVar "flatMap") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "sourceFacts")) (EVar "name")) (EVar "owner"))) (EListLit (EVar "name")) (EListLit)))) (EVar "bindings"))) (DoLet false false (PVar "initializers") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name"))))) (EApp (EVar "valueRoots") (EVar "declarations")))) (DoExpr (EApp (EApp (EVar "reachProgram") (EBinOp "++" (EVar "entries") (EVar "initializers"))) (EVar "program")))))
(DTypeSig false "libraryDeclaration" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "libraryDeclaration" ((PVar "pins") (PCon "DAttrib" PWild (PVar "inner"))) (EApp (EApp (EVar "libraryDeclaration") (EVar "pins")) (EVar "inner")))
(DFunDef false "libraryDeclaration" (PWild (PRec "DData" () true)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PRec "DNewtype" () true)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PCon "DExtern" PWild)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "libraryDeclaration" ((PVar "pins") (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild)) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "pins")))
(DFunDef false "libraryDeclaration" ((PVar "pins") (PCon "DTypeSig" PWild (PVar "name") PWild PWild)) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "pins")))
(DFunDef false "libraryDeclaration" (PWild PWild) (EVar "False"))
(DTypeSig false "driverPins" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "driverPins" ((PVar "libs") (PVar "units")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EApp (EApp (EVar "elem") (EVar "mid")) (EVar "libs")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "flatMap") (EVar "declBinderNames")) (EVar "decls"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "names")))) (EApp (EApp (EVar "map") (EApp (EVar "mangledName") (EVar "mid"))) (EListLit (EVar "autoPrintPinName") (EVar "asyncMainPinName")))))) (EListLit)))) (EVar "units")))
(DTypeSig false "bodilessIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "bodilessIn" ((PVar "libs") (PVar "mid") (PVar "decls")) (EIf (EApp (EApp (EVar "elem") (EVar "mid")) (EVar "libs")) (EApp (EApp (EVar "map") (EVar "bodiless")) (EVar "decls")) (EVar "decls")))
(DTypeSig false "bodiless" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bodiless" ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "bodiless") (EVar "inner"))))
(DFunDef false "bodiless" ((PAs "d" (PCon "DFunDef" (PVar "pub") (PVar "name") (PVar "pats") PWild (PVar "loc") (PVar "binder")))) (EIf (EApp (EVar "isDriverPin") (EVar "name")) (EVar "d") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "pats")) (EVar "droppedBody")) (EVar "loc")) (EVar "binder"))))
(DFunDef false "bodiless" ((PAs "d" (PRec "DImpl" () false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EListLit)))))
(DFunDef false "bodiless" ((PCon "DTest" (PVar "pub") (PVar "name") (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EVar "loc")) (EVar "droppedBody")))
(DFunDef false "bodiless" ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "params")) (EVar "loc")) (EVar "droppedBody")))
(DFunDef false "bodiless" ((PVar "d")) (EVar "d"))
(DTypeSig false "droppedBody" (TyCon "Expr"))
(DFunDef false "droppedBody" () (EApp (EVar "ELit") (EApp (EVar "LInt") (ELit (LInt 0)))))
(DData Public "ScalarProgram" () ((variant "ScalarProgram" (ConNamed (field "object" (TyCon "BytecodeObject")) (field "entry" (TyCon "Int")) (field "kind" (TyCon "Int"))))) ())
(DTypeSig true "runScalarObject" (TyFun (TyCon "ScalarProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runScalarObject" () (EApp (EVar "runScalarWithArgs") (EListLit)))
(DTypeSig false "runScalarWithArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScalarProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "runScalarWithArgs" ((PVar "arguments") (PCon "ScalarProgram" (PVar "object") (PVar "entry") (PVar "kind"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EVar "entry")) (EVar "kind")))))))
(DTypeSig false "runtimeObjectBytes" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "B.Bytes"))))
(DFunDef false "runtimeObjectBytes" ((PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkRuntimeExterns") (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "encodeObject") (EVar "object"))))))
(DData Public "RunProgram" () ((variant "RunProgram" (ConNamed (field "paths" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "outputs" (TyCon "DriveOutputs")) (field "runtime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "facts" (TyCon "ProgramFacts")) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DData Public "PreparedVm" () ((variant "PreparedVm" (ConNamed (field "entry" (TyCon "Int")) (field "bytes" (TyCon "B.Bytes"))))) ())
(DTypeSig true "prepareExecutedVm" (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm"))))
(DFunDef false "prepareExecutedVm" ((PVar "checked")) (ELet false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EFieldAccess (EVar "checked") "paths")) (EFieldAccess (EVar "checked") "outputs")) (EFieldAccess (EVar "checked") "facts")) (EFieldAccess (EVar "checked") "core")) (EFieldAccess (EVar "checked") "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "compilePreparedVm") (ERecordCreate "VmCompileInput" ((fa "inputRequirement" (EApp (EVar "executedMainRequirement") (EVar "modules"))) (fa "inputOwner" (EVar "owner")) (fa "inputRuntime" (EFieldAccess (EVar "checked") "runtime")) (fa "inputFacts" (EVar "executedFacts")) (fa "inputCore" (EFieldAccess (EVar "checked") "core")) (fa "inputModules" (EVar "modules")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EVar "PreparedVm") (EVar "entry")) (EVar "bytes")))))))))))
(DTypeSig false "executedUnits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ProgramFacts") (TyCon "String"))))))))
(DFunDef false "executedUnits" ((PVar "paths") (PVar "outputs") (PVar "facts") (PVar "core") (PVar "unstamped")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped"))) (DoLet false false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts"))) (DoLet false false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules"))) (DoExpr (ETuple (EVar "modules") (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules")) (EVar "owner")))))
(DData Public "LinkCounts" () ((variant "LinkCounts" (ConNamed (field "linked" (TyCon "Int")) (field "instances" (TyCon "Int")) (field "libraryFrames" (TyCon "Int")) (field "held" (TyCon "HeldInBytecode")) (field "lowering" (TyCon "LinkLowering")) (field "drives" (TyCon "Int"))))) ())
(DData Public "LinkLowering" () ((variant "LoweredUser" (ConPos)) (variant "LoweredWhole" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "LinkLowering")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LoweredUser") (PCon "LoweredUser")) () (EVar "True")) (arm (PTuple (PCon "LoweredWhole" (PVar "$der$a0")) (PCon "LoweredWhole" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "LinkLowering")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoweredUser") () (ELit (LString "LoweredUser"))) (arm (PCon "LoweredWhole" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoweredWhole ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DImpl false "Display" ((TyCon "LinkLowering")) () ((im "display" ((PCon "LoweredUser")) (ELit (LString "user"))) (im "display" ((PCon "LoweredWhole" (PVar "reason"))) (EBinOp "++" (EBinOp "++" (ELit (LString "whole:")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))))
(DTypeSig true "prepareExternalVm" (TyFun (TyTuple (TyCon "String") (TyCon "PackageInterface")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))
(DFunDef false "prepareExternalVm" ((PTuple (PVar "digest") (PVar "pkg")) (PVar "fingerprint") (PVar "stdlibRoot") (PVar "checked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "linkWhole") (ELit (LString "external"))) (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "checked")))))
(DTypeSig false "prepareFullVm" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))
(DFunDef false "prepareFullVm" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "checked")) (EMatch (EApp (EApp (EApp (EVar "lowerUserOnly") (EVar "stdlibRoot")) (EVar "pkg")) (EVar "checked")) (arm (PCon "Ok" (PVar "lowered")) () (EApp (EApp (EApp (EApp (EVar "linkLowered") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "lowered"))) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EApp (EApp (EApp (EVar "linkWhole") (EVar "reason")) (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "checked")))))
(DData Public "ServedStdlib" () ((variant "ServedStdlib" (ConNamed (field "stampedModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "fullDrive" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram")))))))) ())
(DTypeSig false "prepareServedVm" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "ServedStdlib") (TyFun (TyCon "RunProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))))
(DFunDef false "prepareServedVm" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "served") (PVar "checked")) (EMatch (EApp (EApp (EApp (EVar "lowerUserOnly") (EVar "stdlibRoot")) (EVar "pkg")) (EApp (EApp (EVar "withServedDeclarations") (EVar "served")) (EVar "checked"))) (arm (PCon "Ok" (PVar "lowered")) () (EApp (EApp (EApp (EApp (EVar "linkLowered") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "lowered"))) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "served") "fullDrive") (ELit LUnit))) (ELam ((PVar "full")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "linkWhole") (EVar "reason")) (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "full"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "prepared") (PVar "counts")) () (EApp (EVar "Ok") (ETuple (EVar "prepared") (ERecordUpdate (EVar "counts") ((fa "drives" (ELit (LInt 2))))))))))))))))
(DTypeSig false "withServedDeclarations" (TyFun (TyCon "ServedStdlib") (TyFun (TyCon "RunProgram") (TyCon "RunProgram"))))
(DFunDef false "withServedDeclarations" ((PVar "served") (PVar "checked")) (EBlock (DoLet false false (PVar "byModule") (EApp (EVar "M.fromList") (EFieldAccess (EVar "served") "stampedModules"))) (DoLet false true (PVar "declared") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EMatch (EVar "decls") (arm (PList) () (ETuple (EVar "mid") (EApp (EApp (EVar "map") (EVar "bodiless")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "mid")) (EVar "byModule")))))) (arm PWild () (ETuple (EVar "mid") (EVar "decls")))))) (DoExpr (ERecordUpdate (EVar "checked") ((fa "modules" (EApp (EApp (EVar "map") (EVar "declared")) (EFieldAccess (EVar "checked") "modules"))))))))
(DData Private "UserLowered" () ((variant "UserLowered" (ConNamed (field "loweredUnit" (TyCon "LinkedUnits")) (field "loweredPins" (TyApp (TyCon "List") (TyCon "String"))) (field "loweredProgram" (TyCon "CProgram")) (field "loweredForeign" (TyApp (TyCon "Elems.Set") (TyCon "String")))))) ())
(DTypeSig false "lowerUserOnly" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UserLowered"))))))
(DFunDef false "lowerUserOnly" ((PVar "stdlibRoot") (PVar "pkg") (PVar "checked")) (EBlock (DoLet false false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EFieldAccess (EVar "checked") "paths")) (EFieldAccess (EVar "checked") "outputs")) (EFieldAccess (EVar "checked") "facts")) (EFieldAccess (EVar "checked") "core")) (EFieldAccess (EVar "checked") "modules"))) (DoLet false false (PVar "libs") (EFieldAccess (EVar "pkg") "modules")) (DoLet false false (PRec "MangledUnits" ((rf "muCore" (PVar "coreD")) (rf "muModules" (PVar "modulesD")) (rf "muOrigins" (PVar "origins"))) false) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EVar "executedFacts") "pfSibling")) (EApp (EApp (EApp (EVar "bodilessIn") (EVar "libs")) (ELit (LString "core"))) (EFieldAccess (EVar "checked") "core"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EApp (EApp (EApp (EVar "bodilessIn") (EVar "libs")) (EVar "mid")) (EVar "decls"))))) (EVar "modules")))) (DoLet false false (PVar "units") (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreD")) (EVar "modulesD"))) (DoLet false false (PVar "pins") (EApp (EApp (EVar "driverPins") (EVar "libs")) (EVar "units"))) (DoLet false false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerUserVm") (EApp (EApp (EVar "linkedRowsOfPackage") (EVar "stdlibRoot")) (EVar "pkg"))) (EVar "libs")) (EVar "userConfig")) (EVar "owner")) (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EVar "executedFacts"))) (EVar "pins")) (EVar "units"))) (DoLet false false (PVar "unit") (ERecordCreate "LinkedUnits" ((fa "unitRuntime" (EFieldAccess (EVar "checked") "runtime")) (fa "unitModules" (EVar "modules")) (fa "unitOwner" (EVar "owner"))))) (DoLet false false (PVar "named") (EApp (EVar "foreignNameSet") (EVar "program"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wholeLoweringClass") (EVar "pkg")) (EVar "pins")) (EVar "units")) (EVar "origins")) (EVar "program")) (EVar "named")) (arm (PCon "None") () (EApp (EVar "Ok") (ERecordCreate "UserLowered" ((fa "loweredUnit" (EVar "unit")) (fa "loweredPins" (EVar "pins")) (fa "loweredProgram" (EVar "program")) (fa "loweredForeign" (EVar "named")))))) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "Err") (EVar "reason")))))))
(DTypeSig false "linkWhole" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts")))))))))
(DFunDef false "linkWhole" ((PVar "reason") (PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "checked")) (EBlock (DoLet false false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EFieldAccess (EVar "checked") "paths")) (EFieldAccess (EVar "checked") "outputs")) (EFieldAccess (EVar "checked") "facts")) (EFieldAccess (EVar "checked") "core")) (EFieldAccess (EVar "checked") "modules"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "linkWholeProgram") (EVar "reason")) (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (ERecordCreate "LinkedUnits" ((fa "unitRuntime" (EFieldAccess (EVar "checked") "runtime")) (fa "unitModules" (EVar "modules")) (fa "unitOwner" (EVar "owner"))))) (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (EVar "linkedConfig")) (EVar "owner")) (EVar "executedFacts")) (EFieldAccess (EVar "checked") "core")) (EVar "modules"))))))
(DData Private "LinkedUnits" () ((variant "LinkedUnits" (ConNamed (field "unitRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "unitModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "unitOwner" (TyCon "String"))))) ())
(DTypeSig false "linkedConfig" (TyCon "PassConfig"))
(DFunDef false "linkedConfig" () (ERecordUpdate (EVar "defaultPassConfig") ((fa "noInline" (EVar "indexTwinNames")))))
(DTypeSig false "userConfig" (TyCon "PassConfig"))
(DFunDef false "userConfig" () (ERecordUpdate (EVar "linkedConfig") ((fa "interpreted" (EVar "True")))))
(DTypeSig false "wholeLoweringClass" (TyFun (TyCon "PackageInterface") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "CProgram") (TyFun (TyApp (TyCon "Elems.Set") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "wholeLoweringClass" ((PVar "pkg") (PVar "pins") (PVar "units") (PVar "origins") (PVar "program") (PVar "named")) (EBlock (DoLet false false (PVar "libs") (EFieldAccess (EVar "pkg") "modules")) (DoLet false false (PVar "libraryUnits") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EVar "elem") (EVar "mid")) (EVar "libs")))) (EVar "units"))) (DoLet false false (PVar "unpinned") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EVar "pins"))) (EApp (EVar "startsWithDigit") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EApp (EApp (EVar "mangledName") (EVar "mid")) (ELit (LString "")))) (EVar "name"))))))) (EApp (EApp (EVar "flatMap") (EVar "declBinderNames")) (EVar "decls"))))) (EVar "libraryUnits"))) (DoLet false false (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "program")) (DoLet false false (PVar "rowNames") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedTables") "ltArities")) (DoLet false false (PVar "keptMains") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EApp (EVar "Elems.has") (EApp (EApp (EVar "mangledName") (EVar "mid")) (ELit (LString "main")))) (EVar "named")))) (EVar "libs"))) (DoLet false false (PVar "unlinkedFunctions") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "Elems.has") (EVar "name")) (EVar "named")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "rowNames")))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "unit")) (EApp (EApp (EVar "flatMap") (EVar "declBinderNames")) (EApp (EVar "snd") (EVar "unit"))))) (EVar "libraryUnits")))) (DoLet false false (PVar "ownKeys") (EApp (EVar "Elems.fromList") (EApp (EApp (EVar "map") (EVar "entryKey")) (EVar "impls")))) (DoLet false false (PVar "packageKeys") (EApp (EVar "Elems.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (EFieldAccess (EVar "row") "key")))) (EFieldAccess (EFieldAccess (EVar "pkg") "plan") "instances")))) (DoLet false false (PVar "unlinkedInstances") (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "Elems.has") (EVar "key")) (EVar "named")) (EApp (EVar "not") (EApp (EApp (EVar "Elems.has") (EVar "key")) (EVar "ownKeys")))) (EApp (EVar "not") (EApp (EApp (EVar "Elems.has") (EVar "key")) (EVar "packageKeys")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EAnnot (EVar "origins") (TyCon "SymbolOrigins")) "impls")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EVar "elem") (EVar "mid")) (EVar "libs"))) (arm (PCon "None") () (EVar "False")))))) (EApp (EVar "omKeys") (EFieldAccess (EAnnot (EVar "origins") (TyCon "SymbolOrigins")) "impls")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "unpinned"))) (EApp (EVar "Some") (ELit (LString "synthesized"))) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "keptMains"))) (EApp (EVar "Some") (ELit (LString "kept"))) (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "unlinkedFunctions")) (EApp (EVar "isEmpty") (EVar "unlinkedInstances")))) (EApp (EVar "Some") (ELit (LString "missing"))) (EVar "None")))))))
(DData Public "SessionObject" () ((variant "SessionObject" (ConNamed (field "object" (TyCon "BytecodeObject")) (field "instances" (TyApp (TyCon "List") (TyCon "LinkedInstance"))) (field "identity" (TyCon "PackageIdentity"))))) ())
(DTypeSig true "compileSessionObject" (TyFun (TyCon "String") (TyFun (TyCon "LinkVerdict") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "Option") (TyCon "PackageIdentity")) (TyFun (TyCon "VmCompileInput") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "SessionObject"))))))))
(DFunDef false "compileSessionObject" ((PVar "root") (PVar "link")) (EBlock (DoLet false false (PVar "compiler") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "link") "linkApplicable")) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "link") "linkPackage") (arm (PCon "Some" (PVar "package")) () (EApp (EVar "Ok") (EVar "package"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the VM session requires its standard library package")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "digest") (PVar "pkg")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "compileSessionWith") (EVar "root")) (EVar "digest")) (EVar "pkg")) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "pkg") "modules")) (EVar "omEmpty"))) (EApp (EApp (EVar "linkedRowsOfPackage") (EVar "root")) (EVar "pkg"))))))))))) (DoExpr (ELam ((PVar "session") (PVar "known") (PVar "input")) (EApp (EApp (EVar "$core.andThen") (EVar "compiler")) (ELam ((PVar "emit")) (EApp (EApp (EApp (EVar "emit") (EVar "session")) (EVar "known")) (EVar "input"))))))))
(DTypeSig false "nativeSiteEncoding" (TyFun (TyCon "PackageInterface") (TyCon "NativeSiteEncoding")))
(DFunDef false "nativeSiteEncoding" ((PVar "pkg")) (EIf (EFieldAccess (EVar "pkg") "nativeRanges") (EVar "ObjectRanges") (EVar "PackedStarts")))
(DTypeSig false "compileSessionWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "LinkedRows") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "Option") (TyCon "PackageIdentity")) (TyFun (TyCon "VmCompileInput") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "SessionObject")))))))))))
(DFunDef false "compileSessionWith" ((PVar "root") (PVar "digest") (PVar "pkg") (PVar "libs") (PVar "lib") (PVar "session") (PVar "known") (PVar "input")) (ELet false (PVar "rows") (EApp (EApp (EVar "extendLinkedInstances") (EApp (EApp (EVar "extendLinkedBindings") (EVar "lib")) (EFieldAccess (EVar "session") "linkedBindings"))) (EFieldAccess (EVar "session") "linkedInstances")) (ELet false (PRec "MangledUnits" ((rf "muCore" (PVar "coreD")) (rf "muModules" (PVar "renamed")) (rf "muOrigins" (PVar "origins"))) false) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EFieldAccess (EVar "input") "inputFacts") "pfSibling")) (EApp (EApp (EVar "map") (EVar "bodiless")) (EFieldAccess (EVar "input") "inputCore"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "input") "inputOwner")) (EVar "decls") (EApp (EApp (EVar "map") (EVar "bodiless")) (EVar "decls")))))) (EFieldAccess (EVar "input") "inputModules"))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "input") "inputOwner")) (EVar "renamed")) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the checked session input has no module")))))) (ELam ((PVar "current")) (ELet false (PVar "heads") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "input") "inputOwner")) (EListLit) (EApp (EApp (EVar "filter") (EApp (EVar "libraryDeclaration") (EListLit))) (EVar "decls"))))) (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreD")) (EVar "renamed"))) (ELet false (PVar "declarations") (EBinOp "++" (EVar "heads") (EVar "current")) (ELet false (PVar "lowered") (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitLinked") (EVar "rows")) (EVar "userConfig")) (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EFieldAccess (EVar "input") "inputFacts"))) (EVar "declarations")) (ELet false (PVar "named") (EApp (EVar "foreignNameSet") (EVar "lowered")) (ELet false (PVar "program") (EApp (EApp (EVar "withNamedInstances") (EVar "named")) (EVar "lowered")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts")) (EVar "program") (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EFieldAccess (EVar "input") "inputRuntime"))) (ELet false (PVar "base") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "pkg") "identity")) (EVar "known")) (ELet false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EVar "base")) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "linkedIdentity") (EListLit)) (EVar "pkg")) (EVar "plan")) (EVar "program"))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectLinked") (EApp (EVar "nativeSiteEncoding") (EVar "pkg"))) (EApp (EApp (EVar "selectNamedNatives") (EFieldAccess (EVar "facts") "factLinked")) (EVar "named"))) (EFieldAccess (EVar "input") "inputRequirement")) (EFieldAccess (EVar "input") "inputOwner")) (EVar "program")) (EVar "plan")))) (ELam ((PVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkRuntimeExterns") (EFieldAccess (EVar "emitted") "references"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "linkedObject") (EVar "digest")) (EVar "pkg")) (EVar "root")) (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "libs")))) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "input") "inputModules")))) (EVar "plan")) (EVar "identity")) (EVar "emitted"))) (ELam ((PVar "object")) (EApp (EVar "Ok") (ERecordCreate "SessionObject" ((fa "object" (EVar "object")) (fa "instances" (EApp (EApp (EApp (EVar "definedInstances") (EFieldAccess (EVar "input") "inputOwner")) (EVar "plan")) (EVar "program"))) (fa "identity" (EApp (EApp (EVar "withPlannedTypes") (EVar "base")) (EVar "identity"))))))))))))))))))))))))))))
(DTypeSig false "definedInstances" (TyFun (TyCon "String") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "LinkedInstance"))))))
(DFunDef false "definedInstances" ((PVar "owner") (PVar "plan") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EApp (EApp (EVar "linkedInstancesOf") (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (EBinOp "==" (EFieldAccess (EVar "row") "owner") (EVar "owner"))))) (EApp (EApp (EVar "instanceRows") (EVar "plan")) (EVar "facts")))) (EApp (EVar "methodRows") (EVar "impls"))))
(DTypeSig false "linkLowered" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "UserLowered") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))
(DFunDef false "linkLowered" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PCon "UserLowered" (PVar "unit") (PVar "pins") (PVar "lowered") (PVar "named"))) (ELet false (PVar "program") (EApp (EApp (EVar "withNamedInstances") (EVar "named")) (EVar "lowered")) (ELet false (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts")) (EVar "program") (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EFieldAccess (EVar "unit") "unitRuntime"))) (ELet false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EFieldAccess (EVar "pkg") "identity")) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "linkedIdentity") (EListLit)) (EVar "pkg")) (EVar "plan")) (EVar "program"))) (ELam ((PVar "identity")) (ELet false (PVar "natives") (EApp (EApp (EVar "selectNamedNatives") (EFieldAccess (EVar "facts") "factLinked")) (EVar "named")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectLinked") (EApp (EVar "nativeSiteEncoding") (EVar "pkg"))) (EVar "natives")) (EApp (EVar "executedMainRequirement") (EFieldAccess (EVar "unit") "unitModules"))) (EFieldAccess (EVar "unit") "unitOwner")) (EVar "program")) (EVar "plan")))) (ELam ((PVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishLinked") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "unit")) (EVar "plan")) (EVar "identity")) (EVar "program")) (EVar "emitted"))) (ELam ((PVar "prepared")) (EApp (EVar "Ok") (ETuple (EVar "prepared") (ERecordCreate "LinkCounts" ((fa "linked" (EApp (EVar "length") (EVar "natives"))) (fa "instances" (EApp (EVar "length") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedInstances"))) (fa "libraryFrames" (ELit (LInt 0))) (fa "held" (ERecordCreate "HeldInBytecode" ((fa "synthesized" (EApp (EApp (EVar "count") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EApp (EApp (EVar "elem") (EVar "name")) (EVar "pins")))) (EVar "binds"))) (fa "specialised" (ELit (LInt 0))) (fa "lifted" (ELit (LInt 0))) (fa "dead" (ELit (LInt 0))) (fa "kept" (ELit (LInt 0)))))) (fa "lowering" (EVar "LoweredUser")) (fa "drives" (ELit (LInt 1)))))))))))))))))))
(DTypeSig false "withNamedInstances" (TyFun (TyApp (TyCon "Elems.Set") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "withNamedInstances" ((PVar "named") (PCon "CProgram" (PVar "binds") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "externs") (PVar "facts"))) (EBlock (DoLet false false (PVar "linked") (EFieldAccess (EVar "facts") "factLinked")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "binds")) (EVar "ctors")) (EVar "ctorTypes")) (EVar "impls")) (EVar "externs")) (ERecordUpdate (EVar "facts") ((fa "factLinked" (ERecordUpdate (EVar "linked") ((fa "linkedInstances" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedInstance")) (EApp (EApp (EVar "Elems.has") (EFieldAccess (EVar "row") "liKey")) (EVar "named"))))) (EFieldAccess (EVar "linked") "linkedInstances"))))))))))))
(DTypeSig false "linkWholeProgram" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "LinkedUnits") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))))
(DFunDef false "linkWholeProgram" ((PVar "reason") (PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "unit") (PVar "program")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EFieldAccess (EVar "unit") "unitRuntime"))) (ELet false (PVar "libs") (EFieldAccess (EVar "pkg") "modules") (ELet false (PVar "links") (EApp (EApp (EApp (EVar "classifyLibraryBindings") (EVar "libs")) (ELam ((PVar "row")) (EApp (EApp (EVar "missingExports") (EVar "pkg")) (EListLit (EVar "row"))))) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program"))) (EVar "program")))) (ELam ((PVar "planned")) (ELet false (PVar "importedKeys") (EApp (EApp (EApp (EVar "linkInstances") (EVar "pkg")) (EVar "planned")) (EVar "program")) (ELet false (PVar "wholePlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EFieldAccess (EVar "pkg") "identity")) (EVar "program")) (ELet false (PVar "retained") (EApp (EApp (EApp (EVar "retainedProgram") (EFieldAccess (EVar "links") "natives")) (EFieldAccess (EVar "links") "deadNames")) (EVar "program")) (ELet false (PVar "plan") (ERecordUpdate (EVar "wholePlan") ((fa "externRequirements" (EApp (EApp (EApp (EVar "planExterns") (EVar "VmBackend")) (EVar "domain")) (EVar "retained"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "linkedIdentity") (EBinOp "++" (EFieldAccess (EVar "links") "refused") (EMatch (EVar "importedKeys") (arm (PCon "Err" (PVar "messages")) () (EVar "messages")) (arm (PCon "Ok" PWild) () (EListLit))))) (EVar "pkg")) (EVar "plan")) (EVar "program"))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EVar "importedKeys"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectWithNatives") (EApp (EVar "nativeSiteEncoding") (EVar "pkg"))) (EFieldAccess (EVar "links") "natives")) (EVar "imported")) (EApp (EVar "executedMainRequirement") (EFieldAccess (EVar "unit") "unitModules"))) (EFieldAccess (EVar "unit") "unitOwner")) (EVar "retained")) (EVar "plan")))) (ELam ((PVar "emitted")) (ELet false (PVar "frames") (EApp (EApp (EApp (EVar "libraryImplFrames") (EVar "libs")) (EVar "program")) (EVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "frames") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the object holds ")) (EApp (EVar "$core.display") (EVar "frames"))) (ELit (LString " library impl frames")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishLinked") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "unit")) (EVar "plan")) (EVar "identity")) (EVar "program")) (EVar "emitted"))) (ELam ((PVar "prepared")) (EApp (EVar "Ok") (ETuple (EVar "prepared") (ERecordCreate "LinkCounts" ((fa "linked" (EApp (EVar "length") (EFieldAccess (EVar "links") "natives"))) (fa "instances" (EApp (EVar "length") (EVar "imported"))) (fa "libraryFrames" (EVar "frames")) (fa "held" (EFieldAccess (EVar "links") "held")) (fa "lowering" (EApp (EVar "LoweredWhole") (EVar "reason"))) (fa "drives" (ELit (LInt 1))))))))))))))))))))))))))))
(DTypeSig false "linkedIdentity" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackageInterface") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "IdentityPlan")))))))
(DFunDef false "linkedIdentity" ((PVar "refusals") (PVar "pkg") (PVar "plan") (PVar "program")) (ELet false (PVar "identityDefects") (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EVar "map") (EVar "renderIdentityDefect")) (EVar "defects")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "refuseUnlinked") (EBinOp "++" (EBinOp "++" (EVar "refusals") (EVar "identityDefects")) (EApp (EApp (EVar "map") (ELam ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "library type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " has no identity in the package"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "ty")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "ty")) (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "types"))))) (EApp (EApp (EVar "libraryTypeNames") (EFieldAccess (EVar "pkg") "modules")) (EVar "program"))))))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (ELam (PWild) (ELit (LString "internal: the refusals gate passed an invalid planned identity")))) (EFieldAccess (EVar "plan") "identity"))))))
(DTypeSig false "refuseUnlinked" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "refuseUnlinked" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "refuseUnlinked" ((PVar "refusals")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the program does not link against the package:\n  ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n  "))) (EVar "refusals")))) (ELit (LString "")))))
(DTypeSig false "finishLinked" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "LinkedUnits") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "IdentityPlan") (TyFun (TyCon "CProgram") (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm")))))))))))
(DFunDef false "finishLinked" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "unit") (PVar "plan") (PVar "identity") (PVar "program") (PVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "linkedObject") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "unit") "unitModules"))) (EVar "plan")) (EVar "identity")) (EVar "emitted"))) (ELam ((PVar "object")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EFieldAccess (EVar "unit") "unitOwner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EVar "PreparedVm") (EVar "entry")) (EVar "bytes")))))))))))
(DTypeSig false "linkedObject" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitPlan") (TyFun (TyCon "IdentityPlan") (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BytecodeObject"))))))))))
(DFunDef false "linkedObject" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "modules") (PVar "plan") (PVar "identity") (PVar "emitted")) (ELet false (PVar "object") (ERecordUpdate (EVar "emitted") ((fa "package" (EApp (EVar "Some") (EVar "digest"))) (fa "needs" (EApp (EApp (EApp (EVar "needsInProgramOrder") (EFieldAccess (EVar "pkg") "modules")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EFieldAccess (EFieldAccess (EVar "plan") "globalInit") "moduleOrder"))) (EBinOp "::" (ELit (LString "core")) (EVar "modules")))) (fa "siteFiles" (EApp (EApp (EApp (EVar "linkedSiteFiles") (EVar "stdlibRoot")) (EFieldAccess (EVar "pkg") "identity")) (EVar "identity"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "validateObject") (EVar "object")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "object"))))))
(DTypeSig true "linkedSiteFiles" (TyFun (TyCon "String") (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "IdentityPlan") (TyApp (TyCon "List") (TyCon "SiteFile"))))))
(DFunDef false "linkedSiteFiles" ((PVar "stdlibRoot") (PVar "pkg") (PVar "plan")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "id"))) (EApp (EApp (EVar "SiteFile") (EVar "id")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "belowPrefix") (EVar "name")))) (ELit (LString "")))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "pkg") "files"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "name") (PVar "id"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "pkg") "files")) (EListLit) (EListLit (EApp (EApp (EVar "SiteFile") (EVar "id")) (EVar "name")))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "plan") "files")))))
(DTypeSig false "belowPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "belowPrefix" ((PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EVar "packageFileMark")) (EVar "name"))))
(DTypeSig false "refuseOtherSources" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "refuseOtherSources" ((PVar "pkg") (PVar "fingerprint")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint") (EVar "fingerprint")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package was built from other stdlib sources than the program is lowered against: package fingerprint ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint"))) (ELit (LString ", sources fingerprint "))) (EApp (EVar "$core.display") (EVar "fingerprint"))) (ELit (LString ""))))))
(DTypeSig false "linkInstances" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linkInstances" ((PVar "pkg") (PVar "planned") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "theirs") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EFieldAccess (EVar "pkg") "plan") "instances")))) (DoLet false false (PVar "mine") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EVar "planned") "instances")))) (DoLet false false (PVar "keys") (EApp (EApp (EVar "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EVar "elem") (EVar "owner")) (EFieldAccess (EVar "pkg") "modules"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoLet false false (PVar "results") (EApp (EApp (EVar "map") (ELam ((PVar "key")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key"))))) (ELit (LString " impl "))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "mine")) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "theirs"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "supers") (EFieldAccess (EVar "b") "supers")) (EBinOp "==" (EFieldAccess (EVar "a") "requirements") (EFieldAccess (EVar "b") "requirements"))) (EBinOp "==" (EFieldAccess (EVar "a") "slots") (EFieldAccess (EVar "b") "slots"))) (EApp (EVar "Ok") (EVar "key")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the package's instance has other supers, requirements or slots")))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the program's plan has no row for it"))))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not an instance of the package")))))))))) (EVar "keys"))) (DoLet false false (PTuple (PVar "messages") (PVar "linked")) (EApp (EVar "partitionResults") (EVar "results"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "messages")) (EApp (EVar "Ok") (EVar "linked")) (EApp (EVar "Err") (EVar "messages"))))))
(DTypeSig true "runPreparedVm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "runPreparedVm" ((PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EFieldAccess (EVar "prepared") "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "runPreparedReporting" (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "runPreparedReporting" ((PCon "None") (PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "runPreparedVm") (EVar "arguments")) (EVar "prepared")))
(DFunDef false "runPreparedReporting" ((PCon "Some" (PVar "spec")) (PVar "arguments") (PVar "prepared")) (EBlock (DoLet false false (PVar "report") (EApp (EVar "prepareVmReport") (EVar "spec"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "vmExecuteReported") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments")) (EFieldAccess (EVar "prepared") "entry")) (EFieldAccess (EVar "report") "entries")) (EFieldAccess (EVar "report") "fallback")) (EFieldAccess (EVar "report") "envelope")) (EFieldAccess (EVar "report") "clean")))))
(DTypeSig true "needsInProgramOrder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "needsInProgramOrder" ((PVar "libs") (PVar "programOrder") (PVar "loaded")) (EBlock (DoLet false false (PVar "wanted") (ELam ((PVar "names")) (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "m")) (EVar "libs")) (EApp (EApp (EVar "elem") (EVar "m")) (EVar "loaded"))))) (EVar "names")))) (DoLet false false (PVar "placed") (EApp (EVar "unique") (EApp (EVar "wanted") (EVar "programOrder")))) (DoLet false true (PVar "isPlaced") (ELam ((PVar "m")) (EApp (EApp (EVar "elem") (EVar "m")) (EVar "placed")))) (DoLet false false (PVar "packaged") (EApp (EVar "wanted") (EVar "libs"))) (DoLet false false (PVar "throughLastPlaced") (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "isPlaced") (EVar "m"))))) (EVar "packaged"))) (DoExpr (EIf (EApp (EApp (EVar "all") (EVar "isPlaced")) (EVar "throughLastPlaced")) (EBinOp "++" (EVar "placed") (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "isPlaced") (EVar "m"))))) (EVar "packaged"))) (EVar "packaged")))))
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
(DTypeSig true "packageApplies" (TyFun (TyApp (TyCon "Option") (TyCon "PackageInterface")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "packageApplies" ((PCon "None") PWild) (EApp (EVar "Err") (ELit (LString "this binary carries no package"))))
(DFunDef false "packageApplies" ((PCon "Some" (PVar "pkg")) (PVar "fingerprint")) (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint")))
(DData Public "VmPath" () ((variant "ViaPackage" (ConPos)) (variant "ViaClosed" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "VmPath")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ViaPackage") (PCon "ViaPackage")) () (EVar "True")) (arm (PTuple (PCon "ViaClosed" (PVar "$der$a0")) (PCon "ViaClosed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Refused" (PVar "$der$a0")) (PCon "Refused" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmPath")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ViaPackage") () (ELit (LString "ViaPackage"))) (arm (PCon "ViaClosed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ViaClosed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Refused" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Refused ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "vmPathFor" (TyFun (TyCon "Bool") (TyFun (TyCon "LinkVerdict") (TyCon "VmPath"))))
(DFunDef false "vmPathFor" ((PVar "reporting") (PVar "verdict")) (EBlock (DoLet false false (PVar "applies") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "verdict") "linkApplicable")) (ELam (PWild) (EMatch (EFieldAccess (EVar "verdict") "linkPackage") (arm (PCon "Some" (PTuple PWild (PVar "pkg"))) ((GBool (EBinOp "&&" (EVar "reporting") (EApp (EVar "not") (EFieldAccess (EVar "pkg") "nativeRanges"))))) (EApp (EVar "Err") (ELit (LString "the native package has no full source ranges for --json")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit))))))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "verdict") "linkPolicy") (EVar "applies")) (arm (PTuple (PCon "LinkClosed") PWild) () (EApp (EVar "ViaClosed") (ELit (LString "MEDAKA_VM_LINK=closed")))) (arm (PTuple PWild (PCon "Ok" PWild)) () (EVar "ViaPackage")) (arm (PTuple (PCon "LinkRequire") (PCon "Err" (PVar "reason"))) () (EApp (EVar "Refused") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK=require: the package does not apply: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PTuple (PCon "LinkAuto") (PCon "Err" (PVar "reason"))) () (EApp (EVar "ViaClosed") (EVar "reason")))))))
(DData Public "LinkReport" () ((variant "ReportLinked" (ConPos (TyCon "LinkCounts"))) (variant "ReportClosed" (ConPos (TyCon "String"))) (variant "ReportRefused" (ConPos (TyCon "String")))) ())
(DTypeSig true "linkReportLine" (TyFun (TyCon "LinkReport") (TyCon "String")))
(DFunDef false "linkReportLine" ((PCon "ReportLinked" (PVar "counts"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "linkReportCounts") (ELit (LString "linked"))) (EFieldAccess (EVar "counts") "linked")) (EFieldAccess (EVar "counts") "instances")) (EFieldAccess (EVar "counts") "libraryFrames")) (EBinOp "++" (EBinOp "++" (ELit (LString " lowered=")) (EApp (EVar "$core.display") (EApp (EVar "display") (EFieldAccess (EVar "counts") "lowering")))) (ELit (LString "")))) (EIf (EBinOp ">" (EFieldAccess (EVar "counts") "drives") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString " drives=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "counts") "drives"))) (ELit (LString ""))) (ELit (LString "")))))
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
(DFunDef false "writeLinkReportFile" ((PVar "file") (PVar "line")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK_REPORT=")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": cannot write the link report: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "reason")))) (ELit (LString ""))))) (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "line"))))
(DTypeSig false "writeListing" (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeListing" ((PVar "prepared")) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_VM_LISTING"))) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LISTING=")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": the prepared object does not decode: "))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString ""))))) (EApp (EVar "decodeObject") (EFieldAccess (EVar "prepared") "bytes")))) (ELam ((PVar "object")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LISTING=")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": cannot write the listing: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "reason")))) (ELit (LString ""))))) (EApp (EApp (EVar "writeFile") (EVar "file")) (EApp (EVar "renderListing") (EVar "object")))))))))
(DTypeSig false "binaryPackage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "PackageInterface")))))))
(DFunDef false "binaryPackage" (PWild) (EMatch (EApp (EVar "vmPackageInterface") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "decodeInterfaceWithDigest") (EVar "text")) (arm (PCon "Ok" (PVar "pkg")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "pkg")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the package interface linked into this binary does not decode: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "")))))))))
(DTypeSig false "sourcesFingerprint" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "sourcesFingerprint" ((PVar "stdlibRoot")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/runtime.mdk")))))) (ELam ((PVar "rsrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/core.mdk")))))) (ELam ((PVar "csrc")) (EApp (EApp (EApp (EVar "stdlibFingerprint") (EVar "stdlibRoot")) (EVar "rsrc")) (EVar "csrc")))))))
(DData Public "LinkVerdict" () ((variant "LinkVerdict" (ConNamed (field "linkPolicy" (TyCon "VmLinkPolicy")) (field "linkPackage" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "PackageInterface")))) (field "linkApplicable" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig false "checkPackageSources" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "checkPackageSources" ((PVar "pkg") PWild (PCon "Some" (PVar "rows"))) (EBlock (DoLet false false (PVar "built") (EApp (EVar "M.fromList") (EFieldAccess (EVar "pkg") "sourceDigests"))) (DoExpr (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "mid") (PVar "digest"))) (EBinOp "/=" (EApp (EApp (EVar "M.get") (EVar "mid")) (EVar "built")) (EApp (EVar "Some") (EVar "digest"))))) (EVar "rows")) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PTuple (PVar "mid") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the package was built from other stdlib sources than the program is lowered against: source digest of ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " differs")))))))))
(DFunDef false "checkPackageSources" ((PVar "pkg") (PVar "root") (PCon "None")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot fingerprint the stdlib under ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EVar "sourcesFingerprint") (EVar "root")))) (ELam ((PVar "sources")) (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "sources")))))
(DTypeSig true "vmLinkVerdict" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))))))
(DFunDef false "vmLinkVerdict" ((PVar "stdlibRoot") (PVar "loaded")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmLinkPolicy") (ELit LUnit))) (ELam ((PVar "policy")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "policy") (EVar "LinkClosed")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "binaryPackage") (ELit LUnit)))) (ELam ((PVar "package")) (ELet false (PVar "applicable") (EMatch (EVar "package") (arm (PCon "None") () (EApp (EApp (EVar "packageApplies") (EVar "None")) (ELit (LString "")))) (arm (PCon "Some" (PTuple PWild (PVar "pkg"))) () (EApp (EApp (EApp (EVar "checkPackageSources") (EVar "pkg")) (EVar "stdlibRoot")) (EApp (EVar "loaded") (ELit LUnit))))) (EApp (EVar "Ok") (ERecordCreate "LinkVerdict" ((fa "linkPolicy" (EVar "policy")) (fa "linkPackage" (EVar "package")) (fa "linkApplicable" (EVar "applicable")))))))))))
(DTypeSig true "prepareRunVm" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict")) (TyFun (TyApp (TyCon "Option") (TyCon "ServedStdlib")) (TyFun (TyCon "RunProgram") (TyFun (TyCon "Bool") (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm")))))))))
(DFunDef false "prepareRunVm" ((PVar "stdlibRoot") (PVar "link") (PVar "served") (PVar "checked") (PVar "reporting")) (EApp (EApp (EVar "$core.andThen") (EVar "link")) (ELam ((PVar "verdict")) (EMatch (ETuple (EApp (EApp (EVar "vmPathFor") (EVar "reporting")) (EVar "verdict")) (EFieldAccess (EVar "verdict") "linkPackage")) (arm (PTuple (PCon "Refused" (PVar "reason")) PWild) () (EApp (EVar "refuseWith") (EVar "reason"))) (arm (PTuple (PCon "ViaClosed" (PVar "reason")) PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportClosed") (EVar "reason")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "prepareExecutedVm") (EVar "checked"))) (ELam ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeListing") (EVar "prepared"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "prepared"))))))))) (arm (PTuple (PCon "ViaPackage") (PCon "Some" (PTuple (PVar "digest") (PVar "pkg")))) () (EBlock (DoLet false false (PVar "prepared") (EMatch (EVar "served") (arm (PCon "Some" (PVar "stdlib")) () (EApp (EApp (EApp (EApp (EApp (EVar "prepareServedVm") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "stdlib")) (EVar "checked"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "prepareFullVm") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "checked"))))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuseWith") (EVar "reason"))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "counts"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportLinked") (EVar "counts")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeListing") (EVar "prepared"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "prepared"))))))))))) (arm (PTuple (PCon "ViaPackage") (PCon "None")) () (EApp (EVar "Err") (ELit (LString "internal: the package applies but this binary has none"))))))))
(DTypeSig false "checkRuntimeExterns" (TyFun (TyApp (TyCon "List") (TyCon "Reference")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "checkRuntimeExterns" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkRuntimeExterns" ((PCons (PCon "RuntimeExtern" (PVar "name")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "nativeCall") (EVar "name")))) (ELam ((PVar "call")) (EMatch (EVar "call") (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "unsupported runtime extern: ")) (EVar "name")))) (arm (PCon "Some" PWild) () (EApp (EVar "checkRuntimeExterns") (EVar "rest")))))))
(DFunDef false "checkRuntimeExterns" ((PCons PWild (PVar "rest"))) (EApp (EVar "checkRuntimeExterns") (EVar "rest")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("frontend" "source_sites") ((mem "stampModulePaths" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "nativeCall" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "mainEntryKey" false) (mem "executedMainRequirement" false) (mem "factsForExecutedTrees" false) (mem "autoPrintPinName" false) (mem "asyncMainPinName" false) (mem "isDriverPin" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "checkedFfiExternTypeNamesModules" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "withCheckedExternSources" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigins" false))))
(DUse false (UseGroup ("backend" "bc_emit") ((mem "NativeSiteEncoding" true) (mem "emitProgramObject" false) (mem "emitProgramObjectWithNatives" false) (mem "emitProgramObjectLinked" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "libraryImplFrames" false))))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "classifyLibraryBindings" false) (mem "LibraryLinks" true) (mem "HeldInBytecode" true) (mem "libraryTypeNames" false) (mem "retainedProgram" false) (mem "selectNamedNatives" false) (mem "foreignNameSet" false) (mem "startsWithDigit" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "FunctionCode" false) (mem "Reference" true) (mem "SiteFile" true) (mem "decodeObject" false) (mem "encodeObject" false))))
(DUse false (UseGroup ("backend" "bc_listing") ((mem "renderListing" false))))
(DUse false (UseGroup ("backend" "bc_validate") ((mem "validateObject" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "planExterns" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" true) (mem "IdentityPlan" true) (mem "renderIdentityDefect" false) (mem "packageFileMark" false) (mem "withPlannedTypes" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "PackageInterface" true) (mem "missingExports" false) (mem "decodeInterfaceWithDigest" false) (mem "linkedRowsOfPackage" false) (mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("tools" "stdlib_fingerprint") ((mem "stdlibFingerprint" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "planPackage" false) (mem "PackagePlan" true) (mem "PackageInstance" true) (mem "instanceRows" false) (mem "methodRows" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("ir" "dispatch_reach") ((mem "reachProgram" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "runtimeDomain" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "externDecls" false) (mem "declBinderNames" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" true) (mem "withSymbolOrigins" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "mangleUnitsEvFor" false) (mem "mangledName" false) (mem "MangledUnits" true))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerProgramEmitChecked" false) (mem "lowerProgramEmitLinked" false) (mem "wholeProgramConfig" false))))
(DUse false (UseGroup ("ir" "trap_sites") ((mem "indexTwinNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false) (mem "defaultPassConfig" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true) (mem "CBind" true) (mem "CImplEntry" true) (mem "DeclFacts" true) (mem "originModule" false) (mem "isModuleMain" false) (mem "implOwner" false) (mem "entryKey" false) (mem "LinkedRows" true) (mem "LinkedInstance" true) (mem "extendLinkedBindings" false) (mem "extendLinkedInstances" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omFromNames" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("ir" "dce") ((mem "dceFilter" false) (mem "valueRoots" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("set") "Elems"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "replaceAll" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("list") ((mem "partitionResults" false) (mem "unique" false) (mem "lookup" false) (mem "dropWhileEnd" false))))
(DUse false (UseGroup ("tools" "vm_report") ((mem "VmReportSpec" false) (mem "prepareVmReport" false))))
(DTypeSig true "entryIndex" (TyFun (TyCon "String") (TyFun (TyCon "DeclFacts") (TyFun (TyApp (TyCon "List") (TyCon "FunctionCode")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "entryIndex" ((PVar "owner") (PVar "facts") (PVar "functions")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PCon "None")) (EApp (EVar "Err") (ELit (LString "VM object has no main entry")))) (clause (PWild (PList) (PCon "Some" (PVar "index"))) (EApp (EVar "Ok") (EMethodRef "index"))) (clause ((PVar "index") (PCons (PVar "entry") (PVar "rest")) (PVar "found")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FunctionCode")) "name")) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "facts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "owner"))) (EMatch (EVar "found") (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "VM object has ambiguous main origins")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "Some") (EMethodRef "index"))))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")) (EVar "found")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "functions")) (EVar "None"))))
(DData Public "VmCompileInput" () ((variant "VmCompileInput" (ConNamed (field "inputRequirement" (TyCon "ManifestRequirement")) (field "inputOwner" (TyCon "String")) (field "inputRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "inputFacts" (TyCon "ProgramFacts")) (field "inputCore" (TyApp (TyCon "List") (TyCon "Decl"))) (field "inputModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DTypeSig true "compilePreparedVm" (TyFun (TyCon "VmCompileInput") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int")))))
(DFunDef false "compilePreparedVm" ((PVar "input")) (ELet false (PVar "owner") (EFieldAccess (EVar "input") "inputOwner") (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (ERecordUpdate (EVar "wholeProgramConfig") ((fa "interpreted" (EVar "True"))))) (EVar "owner")) (EFieldAccess (EVar "input") "inputFacts")) (EFieldAccess (EVar "input") "inputCore")) (EFieldAccess (EVar "input") "inputModules")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EFieldAccess (EVar "input") "inputRuntime"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EVar "emitProgramObject") (EFieldAccess (EVar "input") "inputRequirement")) (EVar "owner")) (EVar "program")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "VmBackend")) (EVar "domain")) (EVar "program"))))) (ELam ((PVar "object")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry"))))))))))))
(DTypeSig true "lowerPreparedVm" (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "CProgram")))))))
(DFunDef false "lowerPreparedVm" ((PVar "config") (PVar "owner") (PVar "facts") (PVar "core") (PVar "modules")) (EBlock (DoLet false false (PRec "MangledUnits" ((rf "muCore" (PVar "coreD")) (rf "muModules" (PVar "modulesD")) (rf "muOrigins" (PVar "origins"))) false) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "core")) (EVar "modules"))) (DoLet false false (PVar "loweredFacts") (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EVar "facts"))) (DoLet false false (PVar "declarations") (EBinOp "++" (EVar "coreD") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modulesD")))) (DoExpr (EApp (EApp (EApp (EVar "reachedFrom") (EVar "owner")) (EVar "declarations")) (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitChecked") (EVar "config")) (EVar "loweredFacts")) (EListLit)) (EApp (EVar "dceFilter") (EVar "declarations")))))))
(DTypeSig false "lowerUserVm" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PassConfig") (TyFun (TyCon "String") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "CProgram")))))))))
(DFunDef false "lowerUserVm" ((PVar "rows") (PVar "libs") (PVar "config") (PVar "owner") (PVar "facts") (PVar "pins") (PVar "units")) (EBlock (DoLet false false (PVar "declarations") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "mid")) (EVar "libs")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "libraryDeclaration") (EVar "pins"))) (EVar "decls")) (EVar "decls")))) (EVar "units"))) (DoExpr (EApp (EApp (EApp (EVar "reachedFrom") (EVar "owner")) (EVar "declarations")) (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitLinked") (EVar "rows")) (EVar "config")) (EVar "facts")) (EApp (EVar "dceFilter") (EVar "declarations")))))))
(DTypeSig false "reachedFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "reachedFrom" ((PVar "owner") (PVar "declarations") (PVar "program")) (EBlock (DoLet false false (PCon "CProgram" (PVar "bindings") PWild PWild PWild PWild (PVar "sourceFacts")) (EVar "program")) (DoLet false false (PVar "entries") (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name")) (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "sourceFacts")) (EVar "name")) (EVar "owner"))) (EListLit (EVar "name")) (EListLit)))) (EVar "bindings"))) (DoLet false false (PVar "initializers") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "isModuleMain") (EVar "sourceFacts")) (EVar "name"))))) (EApp (EVar "valueRoots") (EVar "declarations")))) (DoExpr (EApp (EApp (EVar "reachProgram") (EBinOp "++" (EVar "entries") (EVar "initializers"))) (EVar "program")))))
(DTypeSig false "libraryDeclaration" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "libraryDeclaration" ((PVar "pins") (PCon "DAttrib" PWild (PVar "inner"))) (EApp (EApp (EVar "libraryDeclaration") (EVar "pins")) (EVar "inner")))
(DFunDef false "libraryDeclaration" (PWild (PRec "DData" () true)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PRec "DNewtype" () true)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PCon "DExtern" PWild)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "libraryDeclaration" (PWild (PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "libraryDeclaration" ((PVar "pins") (PCon "DFunDef" PWild (PVar "name") PWild PWild PWild PWild)) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "pins")))
(DFunDef false "libraryDeclaration" ((PVar "pins") (PCon "DTypeSig" PWild (PVar "name") PWild PWild)) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "pins")))
(DFunDef false "libraryDeclaration" (PWild PWild) (EVar "False"))
(DTypeSig false "driverPins" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "driverPins" ((PVar "libs") (PVar "units")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "mid")) (EVar "libs")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EDictApp "flatMap") (EVar "declBinderNames")) (EVar "decls"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "names")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mangledName") (EVar "mid"))) (EListLit (EVar "autoPrintPinName") (EVar "asyncMainPinName")))))) (EListLit)))) (EVar "units")))
(DTypeSig false "bodilessIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "bodilessIn" ((PVar "libs") (PVar "mid") (PVar "decls")) (EIf (EApp (EApp (EDictApp "elem") (EVar "mid")) (EVar "libs")) (EApp (EApp (EMethodRef "map") (EVar "bodiless")) (EVar "decls")) (EVar "decls")))
(DTypeSig false "bodiless" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "bodiless" ((PCon "DAttrib" (PVar "attrs") (PVar "inner"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "bodiless") (EVar "inner"))))
(DFunDef false "bodiless" ((PAs "d" (PCon "DFunDef" (PVar "pub") (PVar "name") (PVar "pats") PWild (PVar "loc") (PVar "binder")))) (EIf (EApp (EVar "isDriverPin") (EVar "name")) (EVar "d") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "name")) (EVar "pats")) (EVar "droppedBody")) (EVar "loc")) (EVar "binder"))))
(DFunDef false "bodiless" ((PAs "d" (PRec "DImpl" () false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EListLit)))))
(DFunDef false "bodiless" ((PCon "DTest" (PVar "pub") (PVar "name") (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EVar "loc")) (EVar "droppedBody")))
(DFunDef false "bodiless" ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") (PVar "loc") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "params")) (EVar "loc")) (EVar "droppedBody")))
(DFunDef false "bodiless" ((PVar "d")) (EVar "d"))
(DTypeSig false "droppedBody" (TyCon "Expr"))
(DFunDef false "droppedBody" () (EApp (EVar "ELit") (EApp (EVar "LInt") (ELit (LInt 0)))))
(DData Public "ScalarProgram" () ((variant "ScalarProgram" (ConNamed (field "object" (TyCon "BytecodeObject")) (field "entry" (TyCon "Int")) (field "kind" (TyCon "Int"))))) ())
(DTypeSig true "runScalarObject" (TyFun (TyCon "ScalarProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "runScalarObject" () (EApp (EVar "runScalarWithArgs") (EListLit)))
(DTypeSig false "runScalarWithArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ScalarProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "runScalarWithArgs" ((PVar "arguments") (PCon "ScalarProgram" (PVar "object") (PVar "entry") (PVar "kind"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EVar "entry")) (EVar "kind")))))))
(DTypeSig false "runtimeObjectBytes" (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "B.Bytes"))))
(DFunDef false "runtimeObjectBytes" ((PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkRuntimeExterns") (EFieldAccess (EVar "object") "references"))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "encodeObject") (EVar "object"))))))
(DData Public "RunProgram" () ((variant "RunProgram" (ConNamed (field "paths" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "outputs" (TyCon "DriveOutputs")) (field "runtime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "facts" (TyCon "ProgramFacts")) (field "core" (TyApp (TyCon "List") (TyCon "Decl"))) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))) ())
(DData Public "PreparedVm" () ((variant "PreparedVm" (ConNamed (field "entry" (TyCon "Int")) (field "bytes" (TyCon "B.Bytes"))))) ())
(DTypeSig true "prepareExecutedVm" (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm"))))
(DFunDef false "prepareExecutedVm" ((PVar "checked")) (ELet false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EFieldAccess (EVar "checked") "paths")) (EFieldAccess (EVar "checked") "outputs")) (EFieldAccess (EVar "checked") "facts")) (EFieldAccess (EVar "checked") "core")) (EFieldAccess (EVar "checked") "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "compilePreparedVm") (ERecordCreate "VmCompileInput" ((fa "inputRequirement" (EApp (EVar "executedMainRequirement") (EVar "modules"))) (fa "inputOwner" (EVar "owner")) (fa "inputRuntime" (EFieldAccess (EVar "checked") "runtime")) (fa "inputFacts" (EVar "executedFacts")) (fa "inputCore" (EFieldAccess (EVar "checked") "core")) (fa "inputModules" (EVar "modules")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EVar "PreparedVm") (EVar "entry")) (EVar "bytes")))))))))))
(DTypeSig false "executedUnits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "DriveOutputs") (TyFun (TyCon "ProgramFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ProgramFacts") (TyCon "String"))))))))
(DFunDef false "executedUnits" ((PVar "paths") (PVar "outputs") (PVar "facts") (PVar "core") (PVar "unstamped")) (EBlock (DoLet false false (PVar "modules") (EApp (EApp (EVar "stampModulePaths") (EVar "paths")) (EVar "unstamped"))) (DoLet false false (PVar "externFacts") (EApp (EApp (EApp (EApp (EApp (EVar "withCheckedExternSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "core")) (EVar "modules")) (EVar "facts"))) (DoLet false false (PCon "EntryKey" (PVar "owner") PWild) (EApp (EVar "mainEntryKey") (EVar "modules"))) (DoExpr (ETuple (EVar "modules") (EApp (EApp (EVar "factsForExecutedTrees") (EVar "externFacts")) (EVar "modules")) (EVar "owner")))))
(DData Public "LinkCounts" () ((variant "LinkCounts" (ConNamed (field "linked" (TyCon "Int")) (field "instances" (TyCon "Int")) (field "libraryFrames" (TyCon "Int")) (field "held" (TyCon "HeldInBytecode")) (field "lowering" (TyCon "LinkLowering")) (field "drives" (TyCon "Int"))))) ())
(DData Public "LinkLowering" () ((variant "LoweredUser" (ConPos)) (variant "LoweredWhole" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "LinkLowering")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "LoweredUser") (PCon "LoweredUser")) () (EVar "True")) (arm (PTuple (PCon "LoweredWhole" (PVar "$der$a0")) (PCon "LoweredWhole" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "LinkLowering")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "LoweredUser") () (ELit (LString "LoweredUser"))) (arm (PCon "LoweredWhole" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LoweredWhole ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DImpl false "Display" ((TyCon "LinkLowering")) () ((im "display" ((PCon "LoweredUser")) (ELit (LString "user"))) (im "display" ((PCon "LoweredWhole" (PVar "reason"))) (EBinOp "++" (EBinOp "++" (ELit (LString "whole:")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))))
(DTypeSig true "prepareExternalVm" (TyFun (TyTuple (TyCon "String") (TyCon "PackageInterface")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))
(DFunDef false "prepareExternalVm" ((PTuple (PVar "digest") (PVar "pkg")) (PVar "fingerprint") (PVar "stdlibRoot") (PVar "checked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "linkWhole") (ELit (LString "external"))) (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "checked")))))
(DTypeSig false "prepareFullVm" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))
(DFunDef false "prepareFullVm" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "checked")) (EMatch (EApp (EApp (EApp (EVar "lowerUserOnly") (EVar "stdlibRoot")) (EVar "pkg")) (EVar "checked")) (arm (PCon "Ok" (PVar "lowered")) () (EApp (EApp (EApp (EApp (EVar "linkLowered") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "lowered"))) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EApp (EApp (EApp (EVar "linkWhole") (EVar "reason")) (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "checked")))))
(DData Public "ServedStdlib" () ((variant "ServedStdlib" (ConNamed (field "stampedModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "fullDrive" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunProgram")))))))) ())
(DTypeSig false "prepareServedVm" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "ServedStdlib") (TyFun (TyCon "RunProgram") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))))
(DFunDef false "prepareServedVm" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "served") (PVar "checked")) (EMatch (EApp (EApp (EApp (EVar "lowerUserOnly") (EVar "stdlibRoot")) (EVar "pkg")) (EApp (EApp (EVar "withServedDeclarations") (EVar "served")) (EVar "checked"))) (arm (PCon "Ok" (PVar "lowered")) () (EApp (EApp (EApp (EApp (EVar "linkLowered") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "lowered"))) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "served") "fullDrive") (ELit LUnit))) (ELam ((PVar "full")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "linkWhole") (EVar "reason")) (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "full"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "prepared") (PVar "counts")) () (EApp (EVar "Ok") (ETuple (EVar "prepared") (ERecordUpdate (EVar "counts") ((fa "drives" (ELit (LInt 2))))))))))))))))
(DTypeSig false "withServedDeclarations" (TyFun (TyCon "ServedStdlib") (TyFun (TyCon "RunProgram") (TyCon "RunProgram"))))
(DFunDef false "withServedDeclarations" ((PVar "served") (PVar "checked")) (EBlock (DoLet false false (PVar "byModule") (EApp (EVar "M.fromList") (EFieldAccess (EVar "served") "stampedModules"))) (DoLet false true (PVar "declared") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EMatch (EVar "decls") (arm (PList) () (ETuple (EVar "mid") (EApp (EApp (EMethodRef "map") (EVar "bodiless")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "mid")) (EVar "byModule")))))) (arm PWild () (ETuple (EVar "mid") (EVar "decls")))))) (DoExpr (ERecordUpdate (EVar "checked") ((fa "modules" (EApp (EApp (EMethodRef "map") (EVar "declared")) (EFieldAccess (EVar "checked") "modules"))))))))
(DData Private "UserLowered" () ((variant "UserLowered" (ConNamed (field "loweredUnit" (TyCon "LinkedUnits")) (field "loweredPins" (TyApp (TyCon "List") (TyCon "String"))) (field "loweredProgram" (TyCon "CProgram")) (field "loweredForeign" (TyApp (TyCon "Elems.Set") (TyCon "String")))))) ())
(DTypeSig false "lowerUserOnly" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "UserLowered"))))))
(DFunDef false "lowerUserOnly" ((PVar "stdlibRoot") (PVar "pkg") (PVar "checked")) (EBlock (DoLet false false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EFieldAccess (EVar "checked") "paths")) (EFieldAccess (EVar "checked") "outputs")) (EFieldAccess (EVar "checked") "facts")) (EFieldAccess (EVar "checked") "core")) (EFieldAccess (EVar "checked") "modules"))) (DoLet false false (PVar "libs") (EFieldAccess (EVar "pkg") "modules")) (DoLet false false (PRec "MangledUnits" ((rf "muCore" (PVar "coreD")) (rf "muModules" (PVar "modulesD")) (rf "muOrigins" (PVar "origins"))) false) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EVar "executedFacts") "pfSibling")) (EApp (EApp (EApp (EVar "bodilessIn") (EVar "libs")) (ELit (LString "core"))) (EFieldAccess (EVar "checked") "core"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EApp (EApp (EApp (EVar "bodilessIn") (EVar "libs")) (EVar "mid")) (EVar "decls"))))) (EVar "modules")))) (DoLet false false (PVar "units") (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreD")) (EVar "modulesD"))) (DoLet false false (PVar "pins") (EApp (EApp (EVar "driverPins") (EVar "libs")) (EVar "units"))) (DoLet false false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerUserVm") (EApp (EApp (EVar "linkedRowsOfPackage") (EVar "stdlibRoot")) (EVar "pkg"))) (EVar "libs")) (EVar "userConfig")) (EVar "owner")) (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EVar "executedFacts"))) (EVar "pins")) (EVar "units"))) (DoLet false false (PVar "unit") (ERecordCreate "LinkedUnits" ((fa "unitRuntime" (EFieldAccess (EVar "checked") "runtime")) (fa "unitModules" (EVar "modules")) (fa "unitOwner" (EVar "owner"))))) (DoLet false false (PVar "named") (EApp (EVar "foreignNameSet") (EVar "program"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wholeLoweringClass") (EVar "pkg")) (EVar "pins")) (EVar "units")) (EVar "origins")) (EVar "program")) (EVar "named")) (arm (PCon "None") () (EApp (EVar "Ok") (ERecordCreate "UserLowered" ((fa "loweredUnit" (EVar "unit")) (fa "loweredPins" (EVar "pins")) (fa "loweredProgram" (EVar "program")) (fa "loweredForeign" (EVar "named")))))) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "Err") (EVar "reason")))))))
(DTypeSig false "linkWhole" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "RunProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts")))))))))
(DFunDef false "linkWhole" ((PVar "reason") (PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "checked")) (EBlock (DoLet false false (PTuple (PVar "modules") (PVar "executedFacts") (PVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "executedUnits") (EFieldAccess (EVar "checked") "paths")) (EFieldAccess (EVar "checked") "outputs")) (EFieldAccess (EVar "checked") "facts")) (EFieldAccess (EVar "checked") "core")) (EFieldAccess (EVar "checked") "modules"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "linkWholeProgram") (EVar "reason")) (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (ERecordCreate "LinkedUnits" ((fa "unitRuntime" (EFieldAccess (EVar "checked") "runtime")) (fa "unitModules" (EVar "modules")) (fa "unitOwner" (EVar "owner"))))) (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (EVar "linkedConfig")) (EVar "owner")) (EVar "executedFacts")) (EFieldAccess (EVar "checked") "core")) (EVar "modules"))))))
(DData Private "LinkedUnits" () ((variant "LinkedUnits" (ConNamed (field "unitRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "unitModules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "unitOwner" (TyCon "String"))))) ())
(DTypeSig false "linkedConfig" (TyCon "PassConfig"))
(DFunDef false "linkedConfig" () (ERecordUpdate (EVar "defaultPassConfig") ((fa "noInline" (EVar "indexTwinNames")))))
(DTypeSig false "userConfig" (TyCon "PassConfig"))
(DFunDef false "userConfig" () (ERecordUpdate (EVar "linkedConfig") ((fa "interpreted" (EVar "True")))))
(DTypeSig false "wholeLoweringClass" (TyFun (TyCon "PackageInterface") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "SymbolOrigins") (TyFun (TyCon "CProgram") (TyFun (TyApp (TyCon "Elems.Set") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "wholeLoweringClass" ((PVar "pkg") (PVar "pins") (PVar "units") (PVar "origins") (PVar "program") (PVar "named")) (EBlock (DoLet false false (PVar "libs") (EFieldAccess (EVar "pkg") "modules")) (DoLet false false (PVar "libraryUnits") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EApp (EApp (EDictApp "elem") (EVar "mid")) (EVar "libs")))) (EVar "units"))) (DoLet false false (PVar "unpinned") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "pins"))) (EApp (EVar "startsWithDigit") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EApp (EApp (EVar "mangledName") (EVar "mid")) (ELit (LString "")))) (EVar "name"))))))) (EApp (EApp (EDictApp "flatMap") (EVar "declBinderNames")) (EVar "decls"))))) (EVar "libraryUnits"))) (DoLet false false (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts")) (EVar "program")) (DoLet false false (PVar "rowNames") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedTables") "ltArities")) (DoLet false false (PVar "keptMains") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EApp (EVar "Elems.has") (EApp (EApp (EVar "mangledName") (EVar "mid")) (ELit (LString "main")))) (EVar "named")))) (EVar "libs"))) (DoLet false false (PVar "unlinkedFunctions") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "Elems.has") (EVar "name")) (EVar "named")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "rowNames")))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "unit")) (EApp (EApp (EDictApp "flatMap") (EVar "declBinderNames")) (EApp (EVar "snd") (EVar "unit"))))) (EVar "libraryUnits")))) (DoLet false false (PVar "ownKeys") (EApp (EVar "Elems.fromList") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EVar "impls")))) (DoLet false false (PVar "packageKeys") (EApp (EVar "Elems.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (EFieldAccess (EVar "row") "key")))) (EFieldAccess (EFieldAccess (EVar "pkg") "plan") "instances")))) (DoLet false false (PVar "unlinkedInstances") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "Elems.has") (EVar "key")) (EVar "named")) (EApp (EVar "not") (EApp (EApp (EVar "Elems.has") (EVar "key")) (EVar "ownKeys")))) (EApp (EVar "not") (EApp (EApp (EVar "Elems.has") (EVar "key")) (EVar "packageKeys")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EAnnot (EVar "origins") (TyCon "SymbolOrigins")) "impls")) (arm (PCon "Some" (PVar "mid")) () (EApp (EApp (EDictApp "elem") (EVar "mid")) (EVar "libs"))) (arm (PCon "None") () (EVar "False")))))) (EApp (EVar "omKeys") (EFieldAccess (EAnnot (EVar "origins") (TyCon "SymbolOrigins")) "impls")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "unpinned"))) (EApp (EVar "Some") (ELit (LString "synthesized"))) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "keptMains"))) (EApp (EVar "Some") (ELit (LString "kept"))) (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "unlinkedFunctions")) (EApp (EMethodRef "isEmpty") (EVar "unlinkedInstances")))) (EApp (EVar "Some") (ELit (LString "missing"))) (EVar "None")))))))
(DData Public "SessionObject" () ((variant "SessionObject" (ConNamed (field "object" (TyCon "BytecodeObject")) (field "instances" (TyApp (TyCon "List") (TyCon "LinkedInstance"))) (field "identity" (TyCon "PackageIdentity"))))) ())
(DTypeSig true "compileSessionObject" (TyFun (TyCon "String") (TyFun (TyCon "LinkVerdict") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "Option") (TyCon "PackageIdentity")) (TyFun (TyCon "VmCompileInput") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "SessionObject"))))))))
(DFunDef false "compileSessionObject" ((PVar "root") (PVar "link")) (EBlock (DoLet false false (PVar "compiler") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "link") "linkApplicable")) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "link") "linkPackage") (arm (PCon "Some" (PVar "package")) () (EApp (EVar "Ok") (EVar "package"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the VM session requires its standard library package")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "digest") (PVar "pkg")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "compileSessionWith") (EVar "root")) (EVar "digest")) (EVar "pkg")) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "pkg") "modules")) (EVar "omEmpty"))) (EApp (EApp (EVar "linkedRowsOfPackage") (EVar "root")) (EVar "pkg"))))))))))) (DoExpr (ELam ((PVar "session") (PVar "known") (PVar "input")) (EApp (EApp (EVar "$core.andThen") (EVar "compiler")) (ELam ((PVar "emit")) (EApp (EApp (EApp (EVar "emit") (EVar "session")) (EVar "known")) (EVar "input"))))))))
(DTypeSig false "nativeSiteEncoding" (TyFun (TyCon "PackageInterface") (TyCon "NativeSiteEncoding")))
(DFunDef false "nativeSiteEncoding" ((PVar "pkg")) (EIf (EFieldAccess (EVar "pkg") "nativeRanges") (EVar "ObjectRanges") (EVar "PackedStarts")))
(DTypeSig false "compileSessionWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "LinkedRows") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "Option") (TyCon "PackageIdentity")) (TyFun (TyCon "VmCompileInput") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "SessionObject")))))))))))
(DFunDef false "compileSessionWith" ((PVar "root") (PVar "digest") (PVar "pkg") (PVar "libs") (PVar "lib") (PVar "session") (PVar "known") (PVar "input")) (ELet false (PVar "rows") (EApp (EApp (EVar "extendLinkedInstances") (EApp (EApp (EVar "extendLinkedBindings") (EVar "lib")) (EFieldAccess (EVar "session") "linkedBindings"))) (EFieldAccess (EVar "session") "linkedInstances")) (ELet false (PRec "MangledUnits" ((rf "muCore" (PVar "coreD")) (rf "muModules" (PVar "renamed")) (rf "muOrigins" (PVar "origins"))) false) (EApp (EApp (EApp (EVar "mangleUnitsEvFor") (EFieldAccess (EFieldAccess (EVar "input") "inputFacts") "pfSibling")) (EApp (EApp (EMethodRef "map") (EVar "bodiless")) (EFieldAccess (EVar "input") "inputCore"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "input") "inputOwner")) (EVar "decls") (EApp (EApp (EMethodRef "map") (EVar "bodiless")) (EVar "decls")))))) (EFieldAccess (EVar "input") "inputModules"))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "input") "inputOwner")) (EVar "renamed")) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the checked session input has no module")))))) (ELam ((PVar "current")) (ELet false (PVar "heads") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "input") "inputOwner")) (EListLit) (EApp (EApp (EMethodRef "filter") (EApp (EVar "libraryDeclaration") (EListLit))) (EVar "decls"))))) (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreD")) (EVar "renamed"))) (ELet false (PVar "declarations") (EBinOp "++" (EVar "heads") (EVar "current")) (ELet false (PVar "lowered") (EApp (EApp (EApp (EApp (EVar "lowerProgramEmitLinked") (EVar "rows")) (EVar "userConfig")) (EApp (EApp (EVar "withSymbolOrigins") (EVar "origins")) (EFieldAccess (EVar "input") "inputFacts"))) (EVar "declarations")) (ELet false (PVar "named") (EApp (EVar "foreignNameSet") (EVar "lowered")) (ELet false (PVar "program") (EApp (EApp (EVar "withNamedInstances") (EVar "named")) (EVar "lowered")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "facts")) (EVar "program") (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EFieldAccess (EVar "input") "inputRuntime"))) (ELet false (PVar "base") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "pkg") "identity")) (EVar "known")) (ELet false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EVar "base")) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "linkedIdentity") (EListLit)) (EVar "pkg")) (EVar "plan")) (EVar "program"))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectLinked") (EApp (EVar "nativeSiteEncoding") (EVar "pkg"))) (EApp (EApp (EVar "selectNamedNatives") (EFieldAccess (EVar "facts") "factLinked")) (EVar "named"))) (EFieldAccess (EVar "input") "inputRequirement")) (EFieldAccess (EVar "input") "inputOwner")) (EVar "program")) (EVar "plan")))) (ELam ((PVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkRuntimeExterns") (EFieldAccess (EVar "emitted") "references"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "linkedObject") (EVar "digest")) (EVar "pkg")) (EVar "root")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "libs")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "input") "inputModules")))) (EVar "plan")) (EVar "identity")) (EVar "emitted"))) (ELam ((PVar "object")) (EApp (EVar "Ok") (ERecordCreate "SessionObject" ((fa "object" (EVar "object")) (fa "instances" (EApp (EApp (EApp (EVar "definedInstances") (EFieldAccess (EVar "input") "inputOwner")) (EVar "plan")) (EVar "program"))) (fa "identity" (EApp (EApp (EVar "withPlannedTypes") (EVar "base")) (EVar "identity"))))))))))))))))))))))))))))
(DTypeSig false "definedInstances" (TyFun (TyCon "String") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "LinkedInstance"))))))
(DFunDef false "definedInstances" ((PVar "owner") (PVar "plan") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EApp (EApp (EVar "linkedInstancesOf") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (EBinOp "==" (EFieldAccess (EVar "row") "owner") (EVar "owner"))))) (EApp (EApp (EVar "instanceRows") (EVar "plan")) (EVar "facts")))) (EApp (EVar "methodRows") (EVar "impls"))))
(DTypeSig false "linkLowered" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "UserLowered") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))
(DFunDef false "linkLowered" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PCon "UserLowered" (PVar "unit") (PVar "pins") (PVar "lowered") (PVar "named"))) (ELet false (PVar "program") (EApp (EApp (EVar "withNamedInstances") (EVar "named")) (EVar "lowered")) (ELet false (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "facts")) (EVar "program") (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EFieldAccess (EVar "unit") "unitRuntime"))) (ELet false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EFieldAccess (EVar "pkg") "identity")) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "linkedIdentity") (EListLit)) (EVar "pkg")) (EVar "plan")) (EVar "program"))) (ELam ((PVar "identity")) (ELet false (PVar "natives") (EApp (EApp (EVar "selectNamedNatives") (EFieldAccess (EVar "facts") "factLinked")) (EVar "named")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectLinked") (EApp (EVar "nativeSiteEncoding") (EVar "pkg"))) (EVar "natives")) (EApp (EVar "executedMainRequirement") (EFieldAccess (EVar "unit") "unitModules"))) (EFieldAccess (EVar "unit") "unitOwner")) (EVar "program")) (EVar "plan")))) (ELam ((PVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishLinked") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "unit")) (EVar "plan")) (EVar "identity")) (EVar "program")) (EVar "emitted"))) (ELam ((PVar "prepared")) (EApp (EVar "Ok") (ETuple (EVar "prepared") (ERecordCreate "LinkCounts" ((fa "linked" (EApp (EMethodRef "length") (EVar "natives"))) (fa "instances" (EApp (EMethodRef "length") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedInstances"))) (fa "libraryFrames" (ELit (LInt 0))) (fa "held" (ERecordCreate "HeldInBytecode" ((fa "synthesized" (EApp (EApp (EDictApp "count") (ELam ((PCon "CBind" (PVar "name") PWild PWild PWild)) (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "pins")))) (EVar "binds"))) (fa "specialised" (ELit (LInt 0))) (fa "lifted" (ELit (LInt 0))) (fa "dead" (ELit (LInt 0))) (fa "kept" (ELit (LInt 0)))))) (fa "lowering" (EVar "LoweredUser")) (fa "drives" (ELit (LInt 1)))))))))))))))))))
(DTypeSig false "withNamedInstances" (TyFun (TyApp (TyCon "Elems.Set") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "withNamedInstances" ((PVar "named") (PCon "CProgram" (PVar "binds") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "externs") (PVar "facts"))) (EBlock (DoLet false false (PVar "linked") (EFieldAccess (EVar "facts") "factLinked")) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "binds")) (EVar "ctors")) (EVar "ctorTypes")) (EVar "impls")) (EVar "externs")) (ERecordUpdate (EVar "facts") ((fa "factLinked" (ERecordUpdate (EVar "linked") ((fa "linkedInstances" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedInstance")) (EApp (EApp (EVar "Elems.has") (EFieldAccess (EVar "row") "liKey")) (EVar "named"))))) (EFieldAccess (EVar "linked") "linkedInstances"))))))))))))
(DTypeSig false "linkWholeProgram" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "LinkedUnits") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "PreparedVm") (TyCon "LinkCounts"))))))))))
(DFunDef false "linkWholeProgram" ((PVar "reason") (PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "unit") (PVar "program")) (ELet false (PVar "domain") (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EFieldAccess (EVar "unit") "unitRuntime"))) (ELet false (PVar "libs") (EFieldAccess (EVar "pkg") "modules") (ELet false (PVar "links") (EApp (EApp (EApp (EVar "classifyLibraryBindings") (EVar "libs")) (ELam ((PVar "row")) (EApp (EApp (EVar "missingExports") (EVar "pkg")) (EListLit (EVar "row"))))) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program"))) (EVar "program")))) (ELam ((PVar "planned")) (ELet false (PVar "importedKeys") (EApp (EApp (EApp (EVar "linkInstances") (EVar "pkg")) (EVar "planned")) (EVar "program")) (ELet false (PVar "wholePlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "VmBackend")) (EVar "domain")) (EFieldAccess (EVar "pkg") "identity")) (EVar "program")) (ELet false (PVar "retained") (EApp (EApp (EApp (EVar "retainedProgram") (EFieldAccess (EVar "links") "natives")) (EFieldAccess (EVar "links") "deadNames")) (EVar "program")) (ELet false (PVar "plan") (ERecordUpdate (EVar "wholePlan") ((fa "externRequirements" (EApp (EApp (EApp (EVar "planExterns") (EVar "VmBackend")) (EVar "domain")) (EVar "retained"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "linkedIdentity") (EBinOp "++" (EFieldAccess (EVar "links") "refused") (EMatch (EVar "importedKeys") (arm (PCon "Err" (PVar "messages")) () (EVar "messages")) (arm (PCon "Ok" PWild) () (EListLit))))) (EVar "pkg")) (EVar "plan")) (EVar "program"))) (ELam ((PVar "identity")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EVar "importedKeys"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectWithNatives") (EApp (EVar "nativeSiteEncoding") (EVar "pkg"))) (EFieldAccess (EVar "links") "natives")) (EVar "imported")) (EApp (EVar "executedMainRequirement") (EFieldAccess (EVar "unit") "unitModules"))) (EFieldAccess (EVar "unit") "unitOwner")) (EVar "retained")) (EVar "plan")))) (ELam ((PVar "emitted")) (ELet false (PVar "frames") (EApp (EApp (EApp (EVar "libraryImplFrames") (EVar "libs")) (EVar "program")) (EVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "frames") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the object holds ")) (EApp (EVar "$core.display") (EVar "frames"))) (ELit (LString " library impl frames")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishLinked") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "unit")) (EVar "plan")) (EVar "identity")) (EVar "program")) (EVar "emitted"))) (ELam ((PVar "prepared")) (EApp (EVar "Ok") (ETuple (EVar "prepared") (ERecordCreate "LinkCounts" ((fa "linked" (EApp (EMethodRef "length") (EFieldAccess (EVar "links") "natives"))) (fa "instances" (EApp (EMethodRef "length") (EVar "imported"))) (fa "libraryFrames" (EVar "frames")) (fa "held" (EFieldAccess (EVar "links") "held")) (fa "lowering" (EApp (EVar "LoweredWhole") (EVar "reason"))) (fa "drives" (ELit (LInt 1))))))))))))))))))))))))))))
(DTypeSig false "linkedIdentity" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PackageInterface") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "IdentityPlan")))))))
(DFunDef false "linkedIdentity" ((PVar "refusals") (PVar "pkg") (PVar "plan") (PVar "program")) (ELet false (PVar "identityDefects") (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Ok" PWild) () (EListLit)) (arm (PCon "Err" (PVar "defects")) () (EApp (EApp (EMethodRef "map") (EVar "renderIdentityDefect")) (EVar "defects")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "refuseUnlinked") (EBinOp "++" (EBinOp "++" (EVar "refusals") (EVar "identityDefects")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ty")) (EBinOp "++" (EBinOp "++" (ELit (LString "library type ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " has no identity in the package"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "ty")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "ty")) (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "types"))))) (EApp (EApp (EVar "libraryTypeNames") (EFieldAccess (EVar "pkg") "modules")) (EVar "program"))))))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (ELam (PWild) (ELit (LString "internal: the refusals gate passed an invalid planned identity")))) (EFieldAccess (EVar "plan") "identity"))))))
(DTypeSig false "refuseUnlinked" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "refuseUnlinked" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "refuseUnlinked" ((PVar "refusals")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the program does not link against the package:\n  ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n  "))) (EVar "refusals")))) (ELit (LString "")))))
(DTypeSig false "finishLinked" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyCon "LinkedUnits") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "IdentityPlan") (TyFun (TyCon "CProgram") (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm")))))))))))
(DFunDef false "finishLinked" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "unit") (PVar "plan") (PVar "identity") (PVar "program") (PVar "emitted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "linkedObject") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "unit") "unitModules"))) (EVar "plan")) (EVar "identity")) (EVar "emitted"))) (ELam ((PVar "object")) (ELet false (PCon "CProgram" PWild PWild PWild PWild PWild (PVar "declared")) (EVar "program") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EFieldAccess (EVar "unit") "unitOwner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "runtimeObjectBytes") (EVar "object"))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EApp (EApp (EVar "PreparedVm") (EVar "entry")) (EVar "bytes")))))))))))
(DTypeSig false "linkedObject" (TyFun (TyCon "String") (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitPlan") (TyFun (TyCon "IdentityPlan") (TyFun (TyCon "BytecodeObject") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "BytecodeObject"))))))))))
(DFunDef false "linkedObject" ((PVar "digest") (PVar "pkg") (PVar "stdlibRoot") (PVar "modules") (PVar "plan") (PVar "identity") (PVar "emitted")) (ELet false (PVar "object") (ERecordUpdate (EVar "emitted") ((fa "package" (EApp (EVar "Some") (EVar "digest"))) (fa "needs" (EApp (EApp (EApp (EVar "needsInProgramOrder") (EFieldAccess (EVar "pkg") "modules")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "module"))) (EFieldAccess (EFieldAccess (EVar "plan") "globalInit") "moduleOrder"))) (EBinOp "::" (ELit (LString "core")) (EVar "modules")))) (fa "siteFiles" (EApp (EApp (EApp (EVar "linkedSiteFiles") (EVar "stdlibRoot")) (EFieldAccess (EVar "pkg") "identity")) (EVar "identity"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "validateObject") (EVar "object")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "object"))))))
(DTypeSig true "linkedSiteFiles" (TyFun (TyCon "String") (TyFun (TyCon "PackageIdentity") (TyFun (TyCon "IdentityPlan") (TyApp (TyCon "List") (TyCon "SiteFile"))))))
(DFunDef false "linkedSiteFiles" ((PVar "stdlibRoot") (PVar "pkg") (PVar "plan")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "id"))) (EApp (EApp (EVar "SiteFile") (EVar "id")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "belowPrefix") (EVar "name")))) (ELit (LString "")))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "pkg") "files"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "name") (PVar "id"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "pkg") "files")) (EListLit) (EListLit (EApp (EApp (EVar "SiteFile") (EVar "id")) (EVar "name")))))) (EApp (EVar "M.entries") (EFieldAccess (EVar "plan") "files")))))
(DTypeSig false "belowPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "belowPrefix" ((PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EVar "packageFileMark")) (EVar "name"))))
(DTypeSig false "refuseOtherSources" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "refuseOtherSources" ((PVar "pkg") (PVar "fingerprint")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint") (EVar "fingerprint")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package was built from other stdlib sources than the program is lowered against: package fingerprint ")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "pkg") "identity") "fingerprint"))) (ELit (LString ", sources fingerprint "))) (EApp (EVar "$core.display") (EVar "fingerprint"))) (ELit (LString ""))))))
(DTypeSig false "linkInstances" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "PackagePlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linkInstances" ((PVar "pkg") (PVar "planned") (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "theirs") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EFieldAccess (EVar "pkg") "plan") "instances")))) (DoLet false false (PVar "mine") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "PackageInstance")) (ETuple (EFieldAccess (EVar "row") "key") (EVar "row"))))) (EFieldAccess (EVar "planned") "instances")))) (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EDictApp "elem") (EVar "owner")) (EFieldAccess (EVar "pkg") "modules"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EVar "impls"))) (EVar "omEmpty"))))) (DoLet false false (PVar "results") (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "implOwner") (EVar "facts")) (EVar "key"))))) (ELit (LString " impl "))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "mine")) (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "theirs"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "a") "supers") (EFieldAccess (EVar "b") "supers")) (EBinOp "==" (EFieldAccess (EVar "a") "requirements") (EFieldAccess (EVar "b") "requirements"))) (EBinOp "==" (EFieldAccess (EVar "a") "slots") (EFieldAccess (EVar "b") "slots"))) (EApp (EVar "Ok") (EVar "key")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the package's instance has other supers, requirements or slots")))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": the program's plan has no row for it"))))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": not an instance of the package")))))))))) (EVar "keys"))) (DoLet false false (PTuple (PVar "messages") (PVar "linked")) (EApp (EVar "partitionResults") (EVar "results"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "messages")) (EApp (EVar "Ok") (EVar "linked")) (EApp (EVar "Err") (EVar "messages"))))))
(DTypeSig true "runPreparedVm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "runPreparedVm" ((PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "vmLoadObject") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments"))) (ELam ((PVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "vmRunScalar") (EVar "program")) (EFieldAccess (EVar "prepared") "entry")) (ELit (LInt 11)))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "runPreparedReporting" (TyFun (TyApp (TyCon "Option") (TyCon "VmReportSpec")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "runPreparedReporting" ((PCon "None") (PVar "arguments") (PVar "prepared")) (EApp (EApp (EVar "runPreparedVm") (EVar "arguments")) (EVar "prepared")))
(DFunDef false "runPreparedReporting" ((PCon "Some" (PVar "spec")) (PVar "arguments") (PVar "prepared")) (EBlock (DoLet false false (PVar "report") (EApp (EVar "prepareVmReport") (EVar "spec"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "vmExecuteReported") (EApp (EVar "B.lendByteBlockUnsafe") (EFieldAccess (EVar "prepared") "bytes"))) (EVar "arguments")) (EFieldAccess (EVar "prepared") "entry")) (EFieldAccess (EVar "report") "entries")) (EFieldAccess (EVar "report") "fallback")) (EFieldAccess (EVar "report") "envelope")) (EFieldAccess (EVar "report") "clean")))))
(DTypeSig true "needsInProgramOrder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "needsInProgramOrder" ((PVar "libs") (PVar "programOrder") (PVar "loaded")) (EBlock (DoLet false false (PVar "wanted") (ELam ((PVar "names")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "m")) (EVar "libs")) (EApp (EApp (EDictApp "elem") (EVar "m")) (EVar "loaded"))))) (EVar "names")))) (DoLet false false (PVar "placed") (EApp (EVar "unique") (EApp (EVar "wanted") (EVar "programOrder")))) (DoLet false true (PVar "isPlaced") (ELam ((PVar "m")) (EApp (EApp (EDictApp "elem") (EVar "m")) (EVar "placed")))) (DoLet false false (PVar "packaged") (EApp (EVar "wanted") (EVar "libs"))) (DoLet false false (PVar "throughLastPlaced") (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "isPlaced") (EVar "m"))))) (EVar "packaged"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (EVar "isPlaced")) (EVar "throughLastPlaced")) (EBinOp "++" (EVar "placed") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "isPlaced") (EVar "m"))))) (EVar "packaged"))) (EVar "packaged")))))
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
(DTypeSig true "packageApplies" (TyFun (TyApp (TyCon "Option") (TyCon "PackageInterface")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "packageApplies" ((PCon "None") PWild) (EApp (EVar "Err") (ELit (LString "this binary carries no package"))))
(DFunDef false "packageApplies" ((PCon "Some" (PVar "pkg")) (PVar "fingerprint")) (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "fingerprint")))
(DData Public "VmPath" () ((variant "ViaPackage" (ConPos)) (variant "ViaClosed" (ConPos (TyCon "String"))) (variant "Refused" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "VmPath")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ViaPackage") (PCon "ViaPackage")) () (EVar "True")) (arm (PTuple (PCon "ViaClosed" (PVar "$der$a0")) (PCon "ViaClosed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Refused" (PVar "$der$a0")) (PCon "Refused" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "VmPath")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ViaPackage") () (ELit (LString "ViaPackage"))) (arm (PCon "ViaClosed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ViaClosed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Refused" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Refused ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "vmPathFor" (TyFun (TyCon "Bool") (TyFun (TyCon "LinkVerdict") (TyCon "VmPath"))))
(DFunDef false "vmPathFor" ((PVar "reporting") (PVar "verdict")) (EBlock (DoLet false false (PVar "applies") (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "verdict") "linkApplicable")) (ELam (PWild) (EMatch (EFieldAccess (EVar "verdict") "linkPackage") (arm (PCon "Some" (PTuple PWild (PVar "pkg"))) ((GBool (EBinOp "&&" (EVar "reporting") (EApp (EVar "not") (EFieldAccess (EVar "pkg") "nativeRanges"))))) (EApp (EVar "Err") (ELit (LString "the native package has no full source ranges for --json")))) (arm PWild () (EApp (EVar "Ok") (ELit LUnit))))))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "verdict") "linkPolicy") (EVar "applies")) (arm (PTuple (PCon "LinkClosed") PWild) () (EApp (EVar "ViaClosed") (ELit (LString "MEDAKA_VM_LINK=closed")))) (arm (PTuple PWild (PCon "Ok" PWild)) () (EVar "ViaPackage")) (arm (PTuple (PCon "LinkRequire") (PCon "Err" (PVar "reason"))) () (EApp (EVar "Refused") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK=require: the package does not apply: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (arm (PTuple (PCon "LinkAuto") (PCon "Err" (PVar "reason"))) () (EApp (EVar "ViaClosed") (EVar "reason")))))))
(DData Public "LinkReport" () ((variant "ReportLinked" (ConPos (TyCon "LinkCounts"))) (variant "ReportClosed" (ConPos (TyCon "String"))) (variant "ReportRefused" (ConPos (TyCon "String")))) ())
(DTypeSig true "linkReportLine" (TyFun (TyCon "LinkReport") (TyCon "String")))
(DFunDef false "linkReportLine" ((PCon "ReportLinked" (PVar "counts"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "linkReportCounts") (ELit (LString "linked"))) (EFieldAccess (EVar "counts") "linked")) (EFieldAccess (EVar "counts") "instances")) (EFieldAccess (EVar "counts") "libraryFrames")) (EBinOp "++" (EBinOp "++" (ELit (LString " lowered=")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EFieldAccess (EVar "counts") "lowering")))) (ELit (LString "")))) (EIf (EBinOp ">" (EFieldAccess (EVar "counts") "drives") (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString " drives=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "counts") "drives"))) (ELit (LString ""))) (ELit (LString "")))))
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
(DFunDef false "writeLinkReportFile" ((PVar "file") (PVar "line")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LINK_REPORT=")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": cannot write the link report: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "reason")))) (ELit (LString ""))))) (EApp (EApp (EVar "writeFile") (EVar "file")) (EVar "line"))))
(DTypeSig false "writeListing" (TyFun (TyCon "PreparedVm") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeListing" ((PVar "prepared")) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_VM_LISTING"))) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "fault")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LISTING=")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": the prepared object does not decode: "))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString ""))))) (EApp (EVar "decodeObject") (EFieldAccess (EVar "prepared") "bytes")))) (ELam ((PVar "object")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_VM_LISTING=")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": cannot write the listing: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "reason")))) (ELit (LString ""))))) (EApp (EApp (EVar "writeFile") (EVar "file")) (EApp (EVar "renderListing") (EVar "object")))))))))
(DTypeSig false "binaryPackage" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "PackageInterface")))))))
(DFunDef false "binaryPackage" (PWild) (EMatch (EApp (EVar "vmPackageInterface") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "text")) () (EMatch (EApp (EVar "decodeInterfaceWithDigest") (EVar "text")) (arm (PCon "Ok" (PVar "pkg")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "pkg")))) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the package interface linked into this binary does not decode: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "")))))))))
(DTypeSig false "sourcesFingerprint" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "sourcesFingerprint" ((PVar "stdlibRoot")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/runtime.mdk")))))) (ELam ((PVar "rsrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibRoot"))) (ELit (LString "/core.mdk")))))) (ELam ((PVar "csrc")) (EApp (EApp (EApp (EVar "stdlibFingerprint") (EVar "stdlibRoot")) (EVar "rsrc")) (EVar "csrc")))))))
(DData Public "LinkVerdict" () ((variant "LinkVerdict" (ConNamed (field "linkPolicy" (TyCon "VmLinkPolicy")) (field "linkPackage" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "PackageInterface")))) (field "linkApplicable" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig false "checkPackageSources" (TyFun (TyCon "PackageInterface") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "checkPackageSources" ((PVar "pkg") PWild (PCon "Some" (PVar "rows"))) (EBlock (DoLet false false (PVar "built") (EApp (EVar "M.fromList") (EFieldAccess (EVar "pkg") "sourceDigests"))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "mid") (PVar "digest"))) (EBinOp "/=" (EApp (EApp (EVar "M.get") (EVar "mid")) (EVar "built")) (EApp (EVar "Some") (EVar "digest"))))) (EVar "rows")) (arm (PCon "None") () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PTuple (PVar "mid") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the package was built from other stdlib sources than the program is lowered against: source digest of ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " differs")))))))))
(DFunDef false "checkPackageSources" ((PVar "pkg") (PVar "root") (PCon "None")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot fingerprint the stdlib under ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EVar "sourcesFingerprint") (EVar "root")))) (ELam ((PVar "sources")) (EApp (EApp (EVar "refuseOtherSources") (EVar "pkg")) (EVar "sources")))))
(DTypeSig true "vmLinkVerdict" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))) (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict"))))))
(DFunDef false "vmLinkVerdict" ((PVar "stdlibRoot") (PVar "loaded")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "vmLinkPolicy") (ELit LUnit))) (ELam ((PVar "policy")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "policy") (EVar "LinkClosed")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "binaryPackage") (ELit LUnit)))) (ELam ((PVar "package")) (ELet false (PVar "applicable") (EMatch (EVar "package") (arm (PCon "None") () (EApp (EApp (EVar "packageApplies") (EVar "None")) (ELit (LString "")))) (arm (PCon "Some" (PTuple PWild (PVar "pkg"))) () (EApp (EApp (EApp (EVar "checkPackageSources") (EVar "pkg")) (EVar "stdlibRoot")) (EApp (EVar "loaded") (ELit LUnit))))) (EApp (EVar "Ok") (ERecordCreate "LinkVerdict" ((fa "linkPolicy" (EVar "policy")) (fa "linkPackage" (EVar "package")) (fa "linkApplicable" (EVar "applicable")))))))))))
(DTypeSig true "prepareRunVm" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "LinkVerdict")) (TyFun (TyApp (TyCon "Option") (TyCon "ServedStdlib")) (TyFun (TyCon "RunProgram") (TyFun (TyCon "Bool") (TyEffect ("IO" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreparedVm")))))))))
(DFunDef false "prepareRunVm" ((PVar "stdlibRoot") (PVar "link") (PVar "served") (PVar "checked") (PVar "reporting")) (EApp (EApp (EVar "$core.andThen") (EVar "link")) (ELam ((PVar "verdict")) (EMatch (ETuple (EApp (EApp (EVar "vmPathFor") (EVar "reporting")) (EVar "verdict")) (EFieldAccess (EVar "verdict") "linkPackage")) (arm (PTuple (PCon "Refused" (PVar "reason")) PWild) () (EApp (EVar "refuseWith") (EVar "reason"))) (arm (PTuple (PCon "ViaClosed" (PVar "reason")) PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportClosed") (EVar "reason")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "prepareExecutedVm") (EVar "checked"))) (ELam ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeListing") (EVar "prepared"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "prepared"))))))))) (arm (PTuple (PCon "ViaPackage") (PCon "Some" (PTuple (PVar "digest") (PVar "pkg")))) () (EBlock (DoLet false false (PVar "prepared") (EMatch (EVar "served") (arm (PCon "Some" (PVar "stdlib")) () (EApp (EApp (EApp (EApp (EApp (EVar "prepareServedVm") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "stdlib")) (EVar "checked"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "prepareFullVm") (EVar "digest")) (EVar "pkg")) (EVar "stdlibRoot")) (EVar "checked"))))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuseWith") (EVar "reason"))) (arm (PCon "Ok" (PTuple (PVar "prepared") (PVar "counts"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeLinkReport") (EApp (EVar "ReportLinked") (EVar "counts")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "writeListing") (EVar "prepared"))) (ELam (PWild) (EApp (EVar "Ok") (EVar "prepared"))))))))))) (arm (PTuple (PCon "ViaPackage") (PCon "None")) () (EApp (EVar "Err") (ELit (LString "internal: the package applies but this binary has none"))))))))
(DTypeSig false "checkRuntimeExterns" (TyFun (TyApp (TyCon "List") (TyCon "Reference")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "checkRuntimeExterns" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "checkRuntimeExterns" ((PCons (PCon "RuntimeExtern" (PVar "name")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "nativeCall") (EVar "name")))) (ELam ((PVar "call")) (EMatch (EVar "call") (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (ELit (LString "unsupported runtime extern: ")) (EVar "name")))) (arm (PCon "Some" PWild) () (EApp (EVar "checkRuntimeExterns") (EVar "rest")))))))
(DFunDef false "checkRuntimeExterns" ((PCons PWild (PVar "rest"))) (EApp (EVar "checkRuntimeExterns") (EVar "rest")))
