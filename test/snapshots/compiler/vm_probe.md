# META
source_lines=632
stages=DESUGAR,MARK
# SOURCE
import tools.vm_run.{
  ScalarProgram(..), compilePreparedVm, VmCompileInput(..), runScalarObject,
  lowerPreparedVm, entryIndex, prepareExternalVm, RunProgram(..), LinkCounts
}
import backend.package_interface.{decodeInterfaceWithDigest}
import tools.stdlib_fingerprint.{stdlibFingerprint}
import driver.front_gate.{frontGate}
import frontend.resolve.{
  openWalk, resolveGraph, resolvedCore, resolvedModules, resolvedRuntime
}
import types.target_profile.{selectedProfile}
import driver.diagnostics.{siblingPairsOf, preludeDriveInputs}
import driver.diag_text.{reportErrorMessages}
import driver.main_autoprint.{
  valueMainCandidate, executedMainInputs, executedTrees
}
import backend.bc_emit.{NativeSiteEncoding(..), emitProgramObjectWithNatives}
import backend.bc_emit_impls.{libraryImplFrames}
import backend.bc_native_exports.{nativeNamesOwnedBy, splitCensus}
import backend.emit_plan.{buildEmitPlan}
import backend.package_plan.{planPackage, exportRowsFor, importedInstanceKeys}
import backend.emit_target.{Backend(..)}
import backend.extern_catalog.{RuntimeExternDomain(..), runtimeDomain}
import backend.llvm_emit.{
  emitProgramForVmExports, makeEmitInput, withNoInlineFns
}
import ir.core_ir.{CProgram(..)}
import ir.method_facts.{ctorFieldTypeNames}
import ir.lower_passes.{noInlineFnNames}
import ir.core_pass.{defaultPassConfig}
import types.tc_types.{Driven(..), ElabResult}
import frontend.ast.{externDecls}
import driver.package_graph.{entryDirOf}
import test_process.{
  medakaRoot, scratchDir, boundedVerb, boundedVerbSeconds, buildWithGc
}
import backend.bc_object.{BytecodeObject, encodeObject}
import bytes as B
import frontend.ast.{Decl, TyConOrigin(..)}
import frontend.parser.{parseLocated}
import frontend.desugar.{desugar, desugarIn, desugarPrelude}
import types.typecheck.{driveInputsFor, elaborateModulesWithReport}
import types.tc_types.{DriveInputs(..), DriveOutputs(..)}
import types.program_facts.{factsOfElab}
import types.publish.{CheckedProgram, PubScheme}
import types.repr.{Mono(..), Scheme(..), normalize}
import types.capability_manifest.{
  EntryKey(..), ManifestRequirement(..), ManifestSelector(..),
  InvocationProtocol(..)
}
import driver.loader.{loadProgramFilesLocatedE}
import driver.load_error.{loadErrorMessage}
import driver.load_records.{idAndDecls, LoadedDecls(..), idAndPath}
import driver.module_trust.{stdlibOwnership}
import driver.import_spelling.{moduleFileOf}
import driver.module_mint.{canonicalPathId}
import driver.project_manifest.{readDeps}
import driver.search_roots.{findProjectRootOrSelf}
import support.path.{dirOf}
import list.{last, init}
import string.{join, lines, startsWith, replaceFirst, trim}
import map as M

scalarKinds : M.Map String Int
scalarKinds = M.fromList [
  ("Int", 0),
  ("Float", 1),
  ("U8", 2),
  ("U16", 3),
  ("U32", 4),
  ("U64", 5),
  ("I32", 6),
  ("I64", 7),
  ("Char", 8),
  ("Bool", 9),
  ("String", 10),
  ("Unit", 11),
]

unitKind : Int
unitKind = 11

scalarKind : Mono -> Option Int
scalarKind ty = match normalize ty
  TCon name OriginBuiltin => M.get name scalarKinds
  TQual inner _ => scalarKind inner
  _ => None

-- [anyMain] accepts a `main` of any type, as kind Unit: nothing prints for it.
checkEntry : Option Int -> Bool -> String -> CheckedProgram -> Result String Int
checkEntry expected anyMain owner checked =
  let schemes = M.fromList checked.cpSchemes
  let found = do
    moduleSchemes <- M.get owner schemes
    scheme <- M.get "main" (M.fromList moduleSchemes)
    let (Forall _ _ _ _ _ ty) = (scheme : PubScheme).psScheme
    scalarKind ty
  if expected == Some 0 && found /= Some 0 then
    Err "VM probe requires main : Int"
  else match found
    Some kind => Ok kind
    None =>
      if anyMain then
        Ok unitKind
      else
        Err "VM value probe requires a builtin scalar main result"

export
compileVmInt : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  Result String (BytecodeObject, Int)
compileVmInt runtime core modules = do
  (ScalarProgram object entry _) <- compileVm (Some 0) [] runtime core modules
  Ok (object, entry)

export
compileVmScalar : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  Result String ScalarProgram
compileVmScalar = compileVm None []

-- [owned] names the modules of the program that are the stdlib's.
compileVm : Option Int ->
  List String ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  Result String ScalarProgram
compileVm expected owned runtime core modules = do
  (elab, owner, entryKey, kind) <- checkVm
    expected
    False
    owned
    runtime
    core
    modules
  (object, entry) <- compilePreparedVm VmCompileInput {
    inputRequirement = CheckedEntry entryKey HostInvocation,
    inputOwner = owner,
    inputRuntime = runtime,
    inputFacts = factsOfElab elab,
    inputCore = elab.erCore,
    inputModules = elab.erModules,
  }
  Ok (ScalarProgram object entry kind)

checkVm : Option Int ->
  Bool ->
  List String ->
  List Decl ->
  List Decl ->
  List (String, List Decl) ->
  Result String (ElabResult, String, EntryKey, Int)
checkVm expected anyMain owned runtime core modules = do
  (owner, _) <- match last modules
    Some entry => Ok entry
    None => Err "VM probe has no entry module"
  let entryKey = EntryKey owner "main"
  let inputs = { driveInputsFor None False owned |
    diManifestRequests = [ExactEntry entryKey HostInvocation],
  }
  let Driven { made = elab, report, ... } =
    elaborateModulesWithReport
      inputs
      False
      None
      (resolveGraph (openWalk runtime core) modules)
  let errors = reportErrorMessages report
  _ <- if isEmpty errors then Ok () else Err (join "\n" errors)
  checked <- match report.trChecked
    Some checked => Ok checked
    None => Err "VM probe requires a checked program"
  kind <- checkEntry expected anyMain owner checked
  Ok (elab, owner, entryKey, kind)

export
runVmModules : String ->
  String ->
  String ->
  List String ->
  <IO> Result String String
runVmModules runtimePath corePath entry roots = do
  runtime <- readFile runtimePath
  core <- readFile corePath
  loaded <- mapErr
    loadErrorMessage
    (loadProgramFilesLocatedE (_ => None) entry roots)
  let modules = map idAndDecls loaded
  let (_, owned) = stdlibOwnership entry roots (dirOf corePath) modules
  object <- compileVm
    None
    owned
    (desugar (parseLocated runtime))
    (desugarPrelude (parseLocated core))
    (map ((owner, decls) => (owner, desugarIn owner decls)) modules)
  runScalarObject object

export
runVmSource : String -> String -> String -> <IO> Result String String
runVmSource runtimePath corePath sourcePath = do
  object <- prepareVmSource None runtimePath corePath sourcePath
  runScalarObject object

prepareVmSource : Option Int ->
  String ->
  String ->
  String ->
  <IO> Result String ScalarProgram
prepareVmSource expected runtimePath corePath sourcePath = do
  runtime <- readFile runtimePath
  core <- readFile corePath
  source <- readFile sourcePath
  compileVm
    expected
    []
    (desugar (parseLocated runtime))
    (desugarPrelude (parseLocated core))
    [("sample", desugarIn "sample" (parseLocated source))]

export
writeVmIntObject : String ->
  String ->
  String ->
  String ->
  <IO> Result String Int
writeVmIntObject runtimePath corePath sourcePath output = do
  (ScalarProgram object entry _) <- prepareVmSource
    (Some 0)
    runtimePath
    corePath
    sourcePath
  bytes <- mapErr display (encodeObject object)
  _ <- writeFileBytes output (B.toArray bytes)
  Ok entry

export
printVmResult : Result String String -> <IO> Unit
printVmResult (Ok value) = println value
printVmResult (Err reason) =
  ePutStrLn reason
  exit 1

-- What a split run produced: the program's stdout and stderr, its exit code,
-- the rows the export table holds, the library items (functions and values,
-- classes C1 and C2) the census says could cross, and the impl and slot frames
-- of library-owned instances the bytecode holds (zero when the native half's
-- dictionaries are imported). A split that links no row ran as bytecode alone.
public export data SplitRun = SplitRun {
  output : String,
  errorOutput : String,
  exitCode : Int,
  linkedRows : Int,
  crossable : Int,
  libraryFrames : Int,
}

-- `PreludeFree` splits a program that imports nothing from the prelude: the
-- core module is the catalog of `extern data` heads and the native half is
-- emitted without a runtime source. `WithPrelude` splits a program built on
-- the real `core.mdk`, as `medaka build` emits it; `core` and every non-entry
-- module of the program are then the native half.
public export data SplitMode = PreludeFree | WithPrelude

-- The module key of the library an `import` spelled `lib` reads in a load with
-- `deps` and the search `roots`; a spelling no root holds keeps its text and is
-- then refused as unknown.
libraryKey : List (String, String) -> List String -> String -> <IO> String
libraryKey deps roots lib = match moduleFileOf deps roots lib
  Some file => canonicalPathId deps roots file
  None => lib

-- Runs the program at `entryPath` split with `arguments` as its program
-- arguments: the modules `libs`, spelled as imports, are the native half (the
-- one lowered program, emitted with an export table) and the entry module is
-- bytecode linked against that table. A library that is not a module of the
-- program is refused. The native half is compiled at `-O0` unless
-- MEDAKA_SPLIT_OPT names another clang level.
export
runVmSplit : SplitMode ->
  List String ->
  String ->
  List String ->
  <Exec, IO, FileRead, FileWrite> Result String SplitRun
runVmSplit mode libs entryPath arguments = do
  runtimeSource <- readFile (medakaRoot () ++ "/stdlib/runtime.mdk")
  coreSource <- readFile (medakaRoot () ++ "/stdlib/core.mdk")
  let catalog =
    join "\n" (filter (startsWith "export extern data ") (lines coreSource))
  let home = entryDirOf (medakaRoot () ++ "/stdlib") entryPath
  let roots = match mode
    PreludeFree => [home]
    WithPrelude => [home, medakaRoot () ++ "/stdlib"]
  loaded <- mapErr
    loadErrorMessage
    (loadProgramFilesLocatedE (_ => None) entryPath roots)
  let deps = readDeps (findProjectRootOrSelf home)
  let libKeys = map (lib => (lib, libraryKey deps roots lib)) libs
  let unknown =
    filter ((_, key) => not (any (m => m.modId == key) loaded)) libKeys
  _ <- match unknown
    [] => Ok ()
    (lib, _) :: _ => Err "library \{lib} is not a module of the program"
  let runtime = desugar (parseLocated runtimeSource)
  let core = match mode
    PreludeFree => desugar (parseLocated catalog)
    WithPrelude => desugarPrelude (parseLocated coreSource)
  let nativeLibs = match mode
    PreludeFree => map snd libKeys
    WithPrelude =>
      "core" :: flatMap (m => [m.modId]) (optionOr [] (init loaded))
  let modules = map idAndDecls loaded
  let (_, owned) =
    stdlibOwnership entryPath roots (medakaRoot () ++ "/stdlib") modules
  (elab, owner, _, kind) <- checkVm
    None
    True
    owned
    runtime
    core
    (map ((name, decls) => (name, desugarIn name decls)) modules)
  let program =
    lowerPreparedVm
      defaultPassConfig
      owner
      (factsOfElab elab)
      elab.erCore
      elab.erModules
  let (CProgram binds _ _ _ _ declared) = program
  let domain = match mode
    PreludeFree => PreludeFreeRuntime
    WithPrelude => runtimeDomain (externDecls runtime)
  let allDecls = elab.erCore ++ flatMap snd elab.erModules
  let input = match mode
    PreludeFree => makeEmitInput RawUnchecked domain [] 0 [] [] ""
    WithPrelude =>
      withNoInlineFns
        (noInlineFnNames allDecls)
        (makeEmitInput
          RawUnchecked
          domain
          (ctorFieldTypeNames allDecls)
          0
          []
          []
          entryPath)
  let plan = buildEmitPlan LlvmBackend domain program
  package <- mapErr (join "; ") (planPackage plan program)
  let rows = length (exportRowsFor nativeLibs package)
  importedKeys <- importedInstanceKeys nativeLibs package program
  nativeText <- emitProgramForVmExports nativeLibs input plan program
  object <- mapErr
    display
    (emitProgramObjectWithNatives
      PackedStarts
      (nativeNamesOwnedBy nativeLibs declared binds)
      importedKeys
      RawUnchecked
      owner
      program
      (buildEmitPlan VmBackend (runtimeDomain (externDecls runtime)) program))
  entry <- entryIndex owner declared object.functions
  bytes <- mapErr display (encodeObject object)
  dir <- scratchDir ()
  let result =
    buildAndRunSplit
      (medakaRoot ())
      dir
      (splitOptLevel ())
      (replaceFirst "@mdk_program_main(" "@unused_program_main(" nativeText)
      bytes
      entry
      kind
      arguments
  _ <- releaseScratch (splitKeep ()) dir entry kind
  (code, output, errorOutput) <- result
  let census = splitCensus nativeLibs program
  Ok
    (SplitRun
      output
      errorOutput
      code
      rows
      (sum (map snd (filter (c => elem (fst c) ["C1", "C2"]) census)))
      (libraryImplFrames nativeLibs program object))

-- The clang level of the split build: the gate's default is the cheap `-O0`;
-- timing a split run against `medaka build` sets MEDAKA_SPLIT_OPT=-O2.
splitOptLevel : Unit -> <IO> String
splitOptLevel () = match getEnv "MEDAKA_SPLIT_OPT"
  Some level => if level == "" then "-O0" else level
  None => "-O0"

-- Timing a split run needs the linked binary without the compile and link
-- time around it. MEDAKA_SPLIT_KEEP=1 leaves the scratch directory in place
-- and prints the command that reruns it, minus the program arguments, on
-- stderr; the caller removes the directory.
splitKeep : Unit -> <IO> Bool
splitKeep () = match getEnv "MEDAKA_SPLIT_KEEP"
  Some flag => flag /= ""
  None => False

-- Removes the scratch directory, or under `keep` leaves it for the rerun
-- command it prints: the directory holds the linked split binary that a timing
-- run needs and the caller of a kept run is the one who removes it.
releaseScratch : Bool -> String -> Int -> Int -> <Exec, IO> Result String Unit
releaseScratch keep dir entry kind =
  if keep then
    ePutStrLn "split command: \{dir}/split \{dir}/sample.bco \{entry} \{kind}"
    Ok ()
  else
    removeScratch dir

-- The exit status of `rm` is not read: a scratch directory left behind must not
-- turn a finished run into an error. Only a failure to spawn it is one.
removeScratch : String -> <Exec> Result String Unit
removeScratch dir = do
  _ <- boundedVerb "rm" ["-rf", dir]
  Ok ()

-- Builds the split binary and runs it: the program's exit code, stdout and
-- stderr. A non-zero exit code is a result, not an error.
buildAndRunSplit : String ->
  String ->
  String ->
  String ->
  B.Bytes ->
  Int ->
  Int ->
  List String ->
  <Exec, IO, FileRead, FileWrite> Result String (Int, String, String)
buildAndRunSplit root dir optLevel nativeText bytes entry kind arguments = do
  _ <- writeFile (dir ++ "/native.ll") nativeText
  _ <- writeFileBytes (dir ++ "/sample.bco") (B.toArray bytes)
  built <- buildWithGc
    300
    "vm-split"
    ([
        "-std=c11",
        optLevel,
        "-pthread",
        "-Wno-override-module",
        "-I" ++ root ++ "/runtime",
        root ++ "/test/vm/split_run.c",
        dir ++ "/native.ll",
      ]
      ++ hostSources root
      ++ ["-o", dir ++ "/split"])
  _ <- match built
    (0, _, _) => Ok ()
    (code, out, err) => Err "split build failed (\{code}): \{out}\{err}"
  boundedVerb
    (dir ++ "/split")
    ([dir ++ "/sample.bco", display entry, display kind] ++ arguments)

-- The C sources every host binary links: the VM runtime and the process runtime.
hostSources : String -> List String
hostSources root =
  vmRuntimeSources root
    ++ [
      root ++ "/runtime/medaka_rt.c",
      root ++ "/runtime/medaka_process.c",
      root ++ "/runtime/medaka_stdio.c",
    ]

-- The VM runtime's sources, which every host binary links.
vmRuntimeSources : String -> List String
vmRuntimeSources root =
  map
    (file => "\{root}/runtime/vm/\{file}.c")
    [
      "interp",
      "leaf",
      "link",
      "stack",
      "value",
      "integer",
      "closure",
      "native",
      "exports",
      "package",
      "session",
      "budget",
      "apply",
      "number",
      "dictionary",
      "constructor",
      "externs",
      "enter",
    ]

-- What a program linked against a package produced: its stdout and stderr, its
-- exit code, and what it linked (`LinkCounts`).
public export data PackageRun = PackageRun {
  programOutput : String,
  programErrors : String,
  programStatus : Int,
  links : LinkCounts,
}

-- The host binary of the package whose native module is the file [packageLl]:
-- the package, the VM runtime and `test/vm/package_run.c`, built beside the
-- package once and rebuilt only when the package or a source it was built from
-- is newer. The package is compiled at `-O0` unless MEDAKA_SPLIT_OPT names
-- another clang level.
export
buildPackageHost : String ->
  <Exec, IO, FileRead, FileWrite> Result String String
buildPackageHost packageLl = do
  let root = medakaRoot ()
  let optLevel = splitOptLevel ()
  let host = "\{packageLl}.host\{optLevel}"
  stale <- hostIsStale root packageLl host
  if not stale then
    Ok host
  else do
    (code, made, err) <- boundedVerb "mktemp" ["\{host}.XXXXXX"]
    _ <- if code == 0 then Ok () else Err "mktemp exited \{code}: \{err}"
    let building = trim made
    built <- buildWithGc
      600
      "vm-package-host"
      ([
          "-std=c11",
          optLevel,
          "-pthread",
          "-Wno-override-module",
          "-I" ++ root ++ "/runtime",
          root ++ "/test/vm/package_run.c",
          packageLl,
        ]
        ++ hostSources root
        ++ ["-o", building])
    _ <- match built
      (0, _, _) => Ok ()
      (status, out, err) =>
        Err "package host build failed (\{status}): \{out}\{err}"
    _ <- boundedVerb "mv" [building, host]
    Ok host

-- True when [host] is absent or something it was built from is newer.
hostIsStale : String -> String -> String -> <Exec, FileRead> Result String Bool
hostIsStale root packageLl host =
  if not (fileExists host) then
    Ok True
  else do
    (_, newer, _) <- boundedVerb "find" [
      packageLl,
      root ++ "/runtime",
      root ++ "/test/vm/package_run.c",
      root ++ "/test/vm/split_run.c",
      "-newer",
      host,
      "-print",
      "-quit",
    ]
    Ok (trim newer /= "")

-- Runs the program at [entryPath] against the package whose interface is the
-- file [interfacePath], on [host] (`buildPackageHost`'s binary), with
-- [arguments] as its program arguments. The program passes the front gate
-- `medaka build` runs (`driver/front_gate.frontGate`, without
-- `--allow-internal`), so a program `build` and `run` refuse is refused here
-- with their diagnostic; it is then type-checked, and its `main` of any type
-- prints as under `run --engine vm`. It is refused before any code is emitted
-- when it does not link against the interface. A non-zero exit code is a
-- result, not an error.
export
runVmPackage : String ->
  String ->
  String ->
  List String ->
  <Exec, IO, FileRead, FileWrite> Result String PackageRun
runVmPackage entryPath host interfacePath arguments = do
  interfaceText <- readFile interfacePath
  package <- decodeInterfaceWithDigest interfaceText
  let stdlibRoot = medakaRoot () ++ "/stdlib"
  rsrc <- readFile (stdlibRoot ++ "/runtime.mdk")
  csrc <- readFile (stdlibRoot ++ "/core.mdk")
  fingerprint <- stdlibFingerprint stdlibRoot rsrc csrc
  front <- frontGate False stdlibRoot rsrc csrc entryPath
  let roots = front.fgRoots
  let loaded = front.fgMods
  let modules = map idAndDecls loaded
  let (flat, owned) = stdlibOwnership entryPath roots stdlibRoot modules
  let inputs =
    preludeDriveInputs
      !selectedProfile
      rsrc
      csrc
      flat
      owned
      (siblingPairsOf roots loaded)
  let runtime = resolvedRuntime front.fgResolved
  let core = resolvedCore front.fgResolved
  let desugared = resolvedModules front.fgResolved
  let driver = EntryKey "async" "runMain"
  let Driven { made = elab, report, outputs } =
    elaborateModulesWithReport
      (executedMainInputs inputs driver desugared)
      (valueMainCandidate core desugared)
      (Some "runMain")
      front.fgResolved
  let errors = reportErrorMessages report
  _ <- if isEmpty errors then Ok () else Err (join "\n" errors)
  (executedCore, executedModules) <- executedTrees
    outputs.doEntryOutcome
    driver
    (core, desugared)
    (elab.erCore, elab.erModules)
  (prepared, counts) <- prepareExternalVm
    package
    fingerprint
    stdlibRoot
    RunProgram {
      paths = map idAndPath loaded,
      outputs = outputs,
      runtime = runtime,
      facts = factsOfElab elab,
      core = executedCore,
      modules = executedModules,
    }
  dir <- scratchDir ()
  _ <- writeFileBytes "\{dir}/program.bco" (B.toArray prepared.bytes)
  (code, out, err) <- boundedVerbSeconds
    300
    host
    (["\{dir}/program.bco", display prepared.entry, display unitKind]
      ++ arguments)
  _ <- removeScratch dir
  Ok (PackageRun out err code counts)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "vm_run") ((mem "ScalarProgram" true) (mem "compilePreparedVm" false) (mem "VmCompileInput" true) (mem "runScalarObject" false) (mem "lowerPreparedVm" false) (mem "entryIndex" false) (mem "prepareExternalVm" false) (mem "RunProgram" true) (mem "LinkCounts" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "decodeInterfaceWithDigest" false))))
(DUse false (UseGroup ("tools" "stdlib_fingerprint") ((mem "stdlibFingerprint" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "frontGate" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "openWalk" false) (mem "resolveGraph" false) (mem "resolvedCore" false) (mem "resolvedModules" false) (mem "resolvedRuntime" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "siblingPairsOf" false) (mem "preludeDriveInputs" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "reportErrorMessages" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "valueMainCandidate" false) (mem "executedMainInputs" false) (mem "executedTrees" false))))
(DUse false (UseGroup ("backend" "bc_emit") ((mem "NativeSiteEncoding" true) (mem "emitProgramObjectWithNatives" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "libraryImplFrames" false))))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "nativeNamesOwnedBy" false) (mem "splitCensus" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "planPackage" false) (mem "exportRowsFor" false) (mem "importedInstanceKeys" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" true) (mem "runtimeDomain" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "emitProgramForVmExports" false) (mem "makeEmitInput" false) (mem "withNoInlineFns" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "defaultPassConfig" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "Driven" true) (mem "ElabResult" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "externDecls" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("test_process") ((mem "medakaRoot" false) (mem "scratchDir" false) (mem "boundedVerb" false) (mem "boundedVerbSeconds" false) (mem "buildWithGc" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "encodeObject" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false) (mem "desugarIn" false) (mem "desugarPrelude" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "elaborateModulesWithReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" false) (mem "PubScheme" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequirement" true) (mem "ManifestSelector" true) (mem "InvocationProtocol" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "idAndDecls" false) (mem "LoadedDecls" true) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "moduleFileOf" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "init" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "lines" false) (mem "startsWith" false) (mem "replaceFirst" false) (mem "trim" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeSig false "scalarKinds" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))
(DFunDef false "scalarKinds" () (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LString "Int")) (ELit (LInt 0))) (ETuple (ELit (LString "Float")) (ELit (LInt 1))) (ETuple (ELit (LString "U8")) (ELit (LInt 2))) (ETuple (ELit (LString "U16")) (ELit (LInt 3))) (ETuple (ELit (LString "U32")) (ELit (LInt 4))) (ETuple (ELit (LString "U64")) (ELit (LInt 5))) (ETuple (ELit (LString "I32")) (ELit (LInt 6))) (ETuple (ELit (LString "I64")) (ELit (LInt 7))) (ETuple (ELit (LString "Char")) (ELit (LInt 8))) (ETuple (ELit (LString "Bool")) (ELit (LInt 9))) (ETuple (ELit (LString "String")) (ELit (LInt 10))) (ETuple (ELit (LString "Unit")) (ELit (LInt 11))))))
(DTypeSig false "unitKind" (TyCon "Int"))
(DFunDef false "unitKind" () (ELit (LInt 11)))
(DTypeSig false "scalarKind" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "scalarKind" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TCon" (PVar "name") (PCon "OriginBuiltin")) () (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "scalarKinds"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "scalarKind") (EVar "inner"))) (arm PWild () (EVar "None"))))
(DTypeSig false "checkEntry" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CheckedProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "checkEntry" ((PVar "expected") (PVar "anyMain") (PVar "owner") (PVar "checked")) (EBlock (DoLet false false (PVar "schemes") (EApp (EVar "M.fromList") (EFieldAccess (EVar "checked") "cpSchemes"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "schemes"))) (ELam ((PVar "moduleSchemes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (ELit (LString "main"))) (EApp (EVar "M.fromList") (EVar "moduleSchemes")))) (ELam ((PVar "scheme")) (ELet false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "ty")) (EFieldAccess (EAnnot (EVar "scheme") (TyCon "PubScheme")) "psScheme") (EApp (EVar "scalarKind") (EVar "ty")))))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "expected") (EApp (EVar "Some") (ELit (LInt 0)))) (EBinOp "/=" (EVar "found") (EApp (EVar "Some") (ELit (LInt 0))))) (EApp (EVar "Err") (ELit (LString "VM probe requires main : Int"))) (EMatch (EVar "found") (arm (PCon "Some" (PVar "kind")) () (EApp (EVar "Ok") (EVar "kind"))) (arm (PCon "None") () (EIf (EVar "anyMain") (EApp (EVar "Ok") (EVar "unitKind")) (EApp (EVar "Err") (ELit (LString "VM value probe requires a builtin scalar main result"))))))))))
(DTypeSig true "compileVmInt" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int")))))))
(DFunDef false "compileVmInt" ((PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "compileVm") (EApp (EVar "Some") (ELit (LInt 0)))) (EListLit)) (EVar "runtime")) (EVar "core")) (EVar "modules"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarProgram" (PVar "object") (PVar "entry") PWild) () (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry"))))))))
(DTypeSig true "compileVmScalar" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScalarProgram"))))))
(DFunDef false "compileVmScalar" () (EApp (EApp (EVar "compileVm") (EVar "None")) (EListLit)))
(DTypeSig false "compileVm" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScalarProgram"))))))))
(DFunDef false "compileVm" ((PVar "expected") (PVar "owned") (PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkVm") (EVar "expected")) (EVar "False")) (EVar "owned")) (EVar "runtime")) (EVar "core")) (EVar "modules"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "elab") (PVar "owner") (PVar "entryKey") (PVar "kind")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "compilePreparedVm") (ERecordCreate "VmCompileInput" ((fa "inputRequirement" (EApp (EApp (EVar "CheckedEntry") (EVar "entryKey")) (EVar "HostInvocation"))) (fa "inputOwner" (EVar "owner")) (fa "inputRuntime" (EVar "runtime")) (fa "inputFacts" (EApp (EVar "factsOfElab") (EVar "elab"))) (fa "inputCore" (EFieldAccess (EVar "elab") "erCore")) (fa "inputModules" (EFieldAccess (EVar "elab") "erModules")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ScalarProgram") (EVar "object")) (EVar "entry")) (EVar "kind"))))))))))))
(DTypeSig false "checkVm" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "ElabResult") (TyCon "String") (TyCon "EntryKey") (TyCon "Int"))))))))))
(DFunDef false "checkVm" ((PVar "expected") (PVar "anyMain") (PVar "owned") (PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "last") (EVar "modules")) (arm (PCon "Some" (PVar "entry")) () (EApp (EVar "Ok") (EVar "entry"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe has no entry module")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "owner") PWild) () (ELet false (PVar "entryKey") (EApp (EApp (EVar "EntryKey") (EVar "owner")) (ELit (LString "main"))) (ELet false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EVar "None")) (EVar "False")) (EVar "owned")) ((fa "diManifestRequests" (EListLit (EApp (EApp (EVar "ExactEntry") (EVar "entryKey")) (EVar "HostInvocation")))))) (ELet false (PRec "Driven" ((rf "made" (PVar "elab")) (rf "report" None)) true) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "False")) (EVar "None")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EVar "runtime")) (EVar "core"))) (EVar "modules"))) (ELet false (PVar "errors") (EApp (EVar "reportErrorMessages") (EVar "report")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "errors")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "errors"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "Some" (PVar "checked")) () (EApp (EVar "Ok") (EVar "checked"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe requires a checked program")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "expected")) (EVar "anyMain")) (EVar "owner")) (EVar "checked"))) (ELam ((PVar "kind")) (EApp (EVar "Ok") (ETuple (EVar "elab") (EVar "owner") (EVar "entryKey") (EVar "kind"))))))))))))))))))
(DTypeSig true "runVmModules" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "runVmModules" ((PVar "runtimePath") (PVar "corePath") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")))) (ELam ((PVar "loaded")) (ELet false (PVar "modules") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "loaded")) (ELet false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EApp (EVar "dirOf") (EVar "corePath"))) (EVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "compileVm") (EVar "None")) (EVar "owned")) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "runtime")))) (EApp (EVar "desugarPrelude") (EApp (EVar "parseLocated") (EVar "core")))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "decls"))) (ETuple (EVar "owner") (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EVar "decls"))))) (EVar "modules")))) (ELam ((PVar "object")) (EApp (EVar "runScalarObject") (EVar "object")))))))))))))
(DTypeSig true "runVmSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "runVmSource" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareVmSource") (EVar "None")) (EVar "runtimePath")) (EVar "corePath")) (EVar "sourcePath"))) (ELam ((PVar "object")) (EApp (EVar "runScalarObject") (EVar "object")))))
(DTypeSig false "prepareVmSource" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScalarProgram"))))))))
(DFunDef false "prepareVmSource" ((PVar "expected") (PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "sourcePath"))) (ELam ((PVar "source")) (EApp (EApp (EApp (EApp (EApp (EVar "compileVm") (EVar "expected")) (EListLit)) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "runtime")))) (EApp (EVar "desugarPrelude") (EApp (EVar "parseLocated") (EVar "core")))) (EListLit (ETuple (ELit (LString "sample")) (EApp (EApp (EVar "desugarIn") (ELit (LString "sample"))) (EApp (EVar "parseLocated") (EVar "source")))))))))))))
(DTypeSig true "writeVmIntObject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "writeVmIntObject" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath") (PVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareVmSource") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "runtimePath")) (EVar "corePath")) (EVar "sourcePath"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarProgram" (PVar "object") (PVar "entry") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "output")) (EApp (EVar "B.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "entry")))))))))))
(DTypeSig true "printVmResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVmResult" ((PCon "Ok" (PVar "value"))) (EApp (EVar "println") (EVar "value")))
(DFunDef false "printVmResult" ((PCon "Err" (PVar "reason"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "reason"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
(DData Public "SplitRun" () ((variant "SplitRun" (ConNamed (field "output" (TyCon "String")) (field "errorOutput" (TyCon "String")) (field "exitCode" (TyCon "Int")) (field "linkedRows" (TyCon "Int")) (field "crossable" (TyCon "Int")) (field "libraryFrames" (TyCon "Int"))))) ())
(DData Public "SplitMode" () ((variant "PreludeFree" (ConPos)) (variant "WithPrelude" (ConPos))) ())
(DTypeSig false "libraryKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "libraryKey" ((PVar "deps") (PVar "roots") (PVar "lib")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "lib")) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "file"))) (arm (PCon "None") () (EVar "lib"))))
(DTypeSig true "runVmSplit" (TyFun (TyCon "SplitMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "SplitRun"))))))))
(DFunDef false "runVmSplit" ((PVar "mode") (PVar "libs") (PVar "entryPath") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib/runtime.mdk"))))) (ELam ((PVar "runtimeSource")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib/core.mdk"))))) (ELam ((PVar "coreSource")) (ELet false (PVar "catalog") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "filter") (EApp (EVar "startsWith") (ELit (LString "export extern data ")))) (EApp (EVar "lines") (EVar "coreSource")))) (ELet false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib")))) (EVar "entryPath")) (ELet false (PVar "roots") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EListLit (EVar "home"))) (arm (PCon "WithPrelude") () (EListLit (EVar "home") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "entryPath")) (EVar "roots")))) (ELam ((PVar "loaded")) (ELet false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home"))) (ELet false (PVar "libKeys") (EApp (EApp (EVar "map") (ELam ((PVar "lib")) (ETuple (EVar "lib") (EApp (EApp (EApp (EVar "libraryKey") (EVar "deps")) (EVar "roots")) (EVar "lib"))))) (EVar "libs")) (ELet false (PVar "unknown") (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "key"))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "modId") (EVar "key")))) (EVar "loaded"))))) (EVar "libKeys")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "unknown") (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PTuple (PVar "lib") PWild) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "library ")) (EApp (EVar "$core.display") (EVar "lib"))) (ELit (LString " is not a module of the program"))))))) (ELam (PWild) (ELet false (PVar "runtime") (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "runtimeSource"))) (ELet false (PVar "core") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "catalog")))) (arm (PCon "WithPrelude") () (EApp (EVar "desugarPrelude") (EApp (EVar "parseLocated") (EVar "coreSource"))))) (ELet false (PVar "nativeLibs") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EApp (EApp (EVar "map") (EVar "snd")) (EVar "libKeys"))) (arm (PCon "WithPrelude") () (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EListLit (EFieldAccess (EVar "m") "modId")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EVar "loaded"))))))) (ELet false (PVar "modules") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "loaded")) (ELet false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entryPath")) (EVar "roots")) (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib")))) (EVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkVm") (EVar "None")) (EVar "True")) (EVar "owned")) (EVar "runtime")) (EVar "core")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "decls"))) (ETuple (EVar "name") (EApp (EApp (EVar "desugarIn") (EVar "name")) (EVar "decls"))))) (EVar "modules")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "elab") (PVar "owner") PWild (PVar "kind")) () (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (EVar "defaultPassConfig")) (EVar "owner")) (EApp (EVar "factsOfElab") (EVar "elab"))) (EFieldAccess (EVar "elab") "erCore")) (EFieldAccess (EVar "elab") "erModules")) (ELet false (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "declared")) (EVar "program") (ELet false (PVar "domain") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EVar "PreludeFreeRuntime")) (arm (PCon "WithPrelude") () (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))))) (ELet false (PVar "allDecls") (EBinOp "++" (EFieldAccess (EVar "elab") "erCore") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "elab") "erModules"))) (ELet false (PVar "input") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EVar "RawUnchecked")) (EVar "domain")) (EListLit)) (ELit (LInt 0))) (EListLit)) (EListLit)) (ELit (LString "")))) (arm (PCon "WithPrelude") () (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "allDecls"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EVar "RawUnchecked")) (EVar "domain")) (EApp (EVar "ctorFieldTypeNames") (EVar "allDecls"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EVar "entryPath"))))) (ELet false (PVar "plan") (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EVar "plan")) (EVar "program")))) (ELam ((PVar "package")) (ELet false (PVar "rows") (EApp (EVar "length") (EApp (EApp (EVar "exportRowsFor") (EVar "nativeLibs")) (EVar "package"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "importedInstanceKeys") (EVar "nativeLibs")) (EVar "package")) (EVar "program"))) (ELam ((PVar "importedKeys")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitProgramForVmExports") (EVar "nativeLibs")) (EVar "input")) (EVar "plan")) (EVar "program"))) (ELam ((PVar "nativeText")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectWithNatives") (EVar "PackedStarts")) (EApp (EApp (EApp (EVar "nativeNamesOwnedBy") (EVar "nativeLibs")) (EVar "declared")) (EVar "binds"))) (EVar "importedKeys")) (EVar "RawUnchecked")) (EVar "owner")) (EVar "program")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "VmBackend")) (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime")))) (EVar "program"))))) (ELam ((PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "scratchDir") (ELit LUnit))) (ELam ((PVar "dir")) (ELet false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildAndRunSplit") (EApp (EVar "medakaRoot") (ELit LUnit))) (EVar "dir")) (EApp (EVar "splitOptLevel") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "@mdk_program_main("))) (ELit (LString "@unused_program_main("))) (EVar "nativeText"))) (EVar "bytes")) (EVar "entry")) (EVar "kind")) (EVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "releaseScratch") (EApp (EVar "splitKeep") (ELit LUnit))) (EVar "dir")) (EVar "entry")) (EVar "kind"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") (PVar "output") (PVar "errorOutput")) () (ELet false (PVar "census") (EApp (EApp (EVar "splitCensus") (EVar "nativeLibs")) (EVar "program")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "SplitRun") (EVar "output")) (EVar "errorOutput")) (EVar "code")) (EVar "rows")) (EApp (EVar "sum") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EApp (EApp (EVar "elem") (EApp (EVar "fst") (EVar "c"))) (EListLit (ELit (LString "C1")) (ELit (LString "C2")))))) (EVar "census"))))) (EApp (EApp (EApp (EVar "libraryImplFrames") (EVar "nativeLibs")) (EVar "program")) (EVar "object")))))))))))))))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "splitOptLevel" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "splitOptLevel" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SPLIT_OPT"))) (arm (PCon "Some" (PVar "level")) () (EIf (EBinOp "==" (EVar "level") (ELit (LString ""))) (ELit (LString "-O0")) (EVar "level"))) (arm (PCon "None") () (ELit (LString "-O0")))))
(DTypeSig false "splitKeep" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "splitKeep" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SPLIT_KEEP"))) (arm (PCon "Some" (PVar "flag")) () (EBinOp "/=" (EVar "flag") (ELit (LString "")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "releaseScratch" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Exec" "IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "releaseScratch" ((PVar "keep") (PVar "dir") (PVar "entry") (PVar "kind")) (EIf (EVar "keep") (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "split command: ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/split "))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/sample.bco "))) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EVar "removeScratch") (EVar "dir"))))
(DTypeSig false "removeScratch" (TyFun (TyCon "String") (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeScratch" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedVerb") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir")))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "buildAndRunSplit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))))))))
(DFunDef false "buildAndRunSplit" ((PVar "root") (PVar "dir") (PVar "optLevel") (PVar "nativeText") (PVar "bytes") (PVar "entry") (PVar "kind") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EBinOp "++" (EVar "dir") (ELit (LString "/native.ll")))) (EVar "nativeText"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EBinOp "++" (EVar "dir") (ELit (LString "/sample.bco")))) (EApp (EVar "B.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "buildWithGc") (ELit (LInt 300))) (ELit (LString "vm-split"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "-std=c11")) (EVar "optLevel") (ELit (LString "-pthread")) (ELit (LString "-Wno-override-module")) (EBinOp "++" (EBinOp "++" (ELit (LString "-I")) (EVar "root")) (ELit (LString "/runtime"))) (EBinOp "++" (EVar "root") (ELit (LString "/test/vm/split_run.c"))) (EBinOp "++" (EVar "dir") (ELit (LString "/native.ll")))) (EApp (EVar "hostSources") (EVar "root"))) (EListLit (ELit (LString "-o")) (EBinOp "++" (EVar "dir") (ELit (LString "/split"))))))) (ELam ((PVar "built")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "built") (arm (PTuple (PLit (LInt 0)) PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PTuple (PVar "code") (PVar "out") (PVar "err")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "split build failed (")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))))) (ELam (PWild) (EApp (EApp (EVar "boundedVerb") (EBinOp "++" (EVar "dir") (ELit (LString "/split")))) (EBinOp "++" (EListLit (EBinOp "++" (EVar "dir") (ELit (LString "/sample.bco"))) (EApp (EVar "display") (EVar "entry")) (EApp (EVar "display") (EVar "kind"))) (EVar "arguments"))))))))))))
(DTypeSig false "hostSources" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hostSources" ((PVar "root")) (EBinOp "++" (EApp (EVar "vmRuntimeSources") (EVar "root")) (EListLit (EBinOp "++" (EVar "root") (ELit (LString "/runtime/medaka_rt.c"))) (EBinOp "++" (EVar "root") (ELit (LString "/runtime/medaka_process.c"))) (EBinOp "++" (EVar "root") (ELit (LString "/runtime/medaka_stdio.c"))))))
(DTypeSig false "vmRuntimeSources" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "vmRuntimeSources" ((PVar "root")) (EApp (EApp (EVar "map") (ELam ((PVar "file")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/runtime/vm/"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ".c"))))) (EListLit (ELit (LString "interp")) (ELit (LString "leaf")) (ELit (LString "link")) (ELit (LString "stack")) (ELit (LString "value")) (ELit (LString "integer")) (ELit (LString "closure")) (ELit (LString "native")) (ELit (LString "exports")) (ELit (LString "package")) (ELit (LString "session")) (ELit (LString "budget")) (ELit (LString "apply")) (ELit (LString "number")) (ELit (LString "dictionary")) (ELit (LString "constructor")) (ELit (LString "externs")) (ELit (LString "enter")))))
(DData Public "PackageRun" () ((variant "PackageRun" (ConNamed (field "programOutput" (TyCon "String")) (field "programErrors" (TyCon "String")) (field "programStatus" (TyCon "Int")) (field "links" (TyCon "LinkCounts"))))) ())
(DTypeSig true "buildPackageHost" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "buildPackageHost" ((PVar "packageLl")) (ELet false (PVar "root") (EApp (EVar "medakaRoot") (ELit LUnit)) (ELet false (PVar "optLevel") (EApp (EVar "splitOptLevel") (ELit LUnit)) (ELet false (PVar "host") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "packageLl"))) (ELit (LString ".host"))) (EApp (EVar "$core.display") (EVar "optLevel"))) (ELit (LString ""))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hostIsStale") (EVar "root")) (EVar "packageLl")) (EVar "host"))) (ELam ((PVar "stale")) (EIf (EApp (EVar "not") (EVar "stale")) (EApp (EVar "Ok") (EVar "host")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedVerb") (ELit (LString "mktemp"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "host"))) (ELit (LString ".XXXXXX")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") (PVar "made") (PVar "err")) () (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mktemp exited ")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "")))))) (ELam (PWild) (ELet false (PVar "building") (EApp (EVar "trim") (EVar "made")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "buildWithGc") (ELit (LInt 600))) (ELit (LString "vm-package-host"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "-std=c11")) (EVar "optLevel") (ELit (LString "-pthread")) (ELit (LString "-Wno-override-module")) (EBinOp "++" (EBinOp "++" (ELit (LString "-I")) (EVar "root")) (ELit (LString "/runtime"))) (EBinOp "++" (EVar "root") (ELit (LString "/test/vm/package_run.c"))) (EVar "packageLl")) (EApp (EVar "hostSources") (EVar "root"))) (EListLit (ELit (LString "-o")) (EVar "building"))))) (ELam ((PVar "built")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "built") (arm (PTuple (PLit (LInt 0)) PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PTuple (PVar "status") (PVar "out") (PVar "err")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "package host build failed (")) (EApp (EVar "$core.display") (EVar "status"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedVerb") (ELit (LString "mv"))) (EListLit (EVar "building") (EVar "host")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "host"))))))))))))))))))))))
(DTypeSig false "hostIsStale" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Exec" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))))
(DFunDef false "hostIsStale" ((PVar "root") (PVar "packageLl") (PVar "host")) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "host"))) (EApp (EVar "Ok") (EVar "True")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedVerb") (ELit (LString "find"))) (EListLit (EVar "packageLl") (EBinOp "++" (EVar "root") (ELit (LString "/runtime"))) (EBinOp "++" (EVar "root") (ELit (LString "/test/vm/package_run.c"))) (EBinOp "++" (EVar "root") (ELit (LString "/test/vm/split_run.c"))) (ELit (LString "-newer")) (EVar "host") (ELit (LString "-print")) (ELit (LString "-quit"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "newer") PWild) () (EApp (EVar "Ok") (EBinOp "/=" (EApp (EVar "trim") (EVar "newer")) (ELit (LString ""))))))))))
(DTypeSig true "runVmPackage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageRun"))))))))
(DFunDef false "runVmPackage" ((PVar "entryPath") (PVar "host") (PVar "interfacePath") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "interfacePath"))) (ELam ((PVar "interfaceText")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeInterfaceWithDigest") (EVar "interfaceText"))) (ELam ((PVar "package")) (ELet false (PVar "stdlibRoot") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EVar "stdlibRoot") (ELit (LString "/runtime.mdk"))))) (ELam ((PVar "rsrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EVar "stdlibRoot") (ELit (LString "/core.mdk"))))) (ELam ((PVar "csrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "stdlibFingerprint") (EVar "stdlibRoot")) (EVar "rsrc")) (EVar "csrc"))) (ELam ((PVar "fingerprint")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "frontGate") (EVar "False")) (EVar "stdlibRoot")) (EVar "rsrc")) (EVar "csrc")) (EVar "entryPath"))) (ELam ((PVar "front")) (ELet false (PVar "roots") (EFieldAccess (EVar "front") "fgRoots") (ELet false (PVar "loaded") (EFieldAccess (EVar "front") "fgMods") (ELet false (PVar "modules") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "loaded")) (ELet false (PTuple (PVar "flat") (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entryPath")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "modules")) (ELet false (PVar "inputs") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "preludeDriveInputs") (EUnOp "!" (EVar "selectedProfile"))) (EVar "rsrc")) (EVar "csrc")) (EVar "flat")) (EVar "owned")) (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "loaded"))) (ELet false (PVar "runtime") (EApp (EVar "resolvedRuntime") (EFieldAccess (EVar "front") "fgResolved")) (ELet false (PVar "core") (EApp (EVar "resolvedCore") (EFieldAccess (EVar "front") "fgResolved")) (ELet false (PVar "desugared") (EApp (EVar "resolvedModules") (EFieldAccess (EVar "front") "fgResolved")) (ELet false (PVar "driver") (EApp (EApp (EVar "EntryKey") (ELit (LString "async"))) (ELit (LString "runMain"))) (ELet false (PRec "Driven" ((rf "made" (PVar "elab")) (rf "report" None) (rf "outputs" None)) false) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EApp (EApp (EApp (EVar "executedMainInputs") (EVar "inputs")) (EVar "driver")) (EVar "desugared"))) (EApp (EApp (EVar "valueMainCandidate") (EVar "core")) (EVar "desugared"))) (EApp (EVar "Some") (ELit (LString "runMain")))) (EFieldAccess (EVar "front") "fgResolved")) (ELet false (PVar "errors") (EApp (EVar "reportErrorMessages") (EVar "report")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "errors")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "errors"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "executedTrees") (EFieldAccess (EVar "outputs") "doEntryOutcome")) (EVar "driver")) (ETuple (EVar "core") (EVar "desugared"))) (ETuple (EFieldAccess (EVar "elab") "erCore") (EFieldAccess (EVar "elab") "erModules")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "executedCore") (PVar "executedModules")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareExternalVm") (EVar "package")) (EVar "fingerprint")) (EVar "stdlibRoot")) (ERecordCreate "RunProgram" ((fa "paths" (EApp (EApp (EVar "map") (EVar "idAndPath")) (EVar "loaded"))) (fa "outputs" (EVar "outputs")) (fa "runtime" (EVar "runtime")) (fa "facts" (EApp (EVar "factsOfElab") (EVar "elab"))) (fa "core" (EVar "executedCore")) (fa "modules" (EVar "executedModules")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "prepared") (PVar "counts")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "scratchDir") (ELit LUnit))) (ELam ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/program.bco")))) (EApp (EVar "B.toArray") (EFieldAccess (EVar "prepared") "bytes")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "boundedVerbSeconds") (ELit (LInt 300))) (EVar "host")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/program.bco"))) (EApp (EVar "display") (EFieldAccess (EVar "prepared") "entry")) (EApp (EVar "display") (EVar "unitKind"))) (EVar "arguments")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") (PVar "out") (PVar "err")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeScratch") (EVar "dir"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "PackageRun") (EVar "out")) (EVar "err")) (EVar "code")) (EVar "counts"))))))))))))))))))))))))))))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("tools" "vm_run") ((mem "ScalarProgram" true) (mem "compilePreparedVm" false) (mem "VmCompileInput" true) (mem "runScalarObject" false) (mem "lowerPreparedVm" false) (mem "entryIndex" false) (mem "prepareExternalVm" false) (mem "RunProgram" true) (mem "LinkCounts" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "decodeInterfaceWithDigest" false))))
(DUse false (UseGroup ("tools" "stdlib_fingerprint") ((mem "stdlibFingerprint" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "frontGate" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "openWalk" false) (mem "resolveGraph" false) (mem "resolvedCore" false) (mem "resolvedModules" false) (mem "resolvedRuntime" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "siblingPairsOf" false) (mem "preludeDriveInputs" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "reportErrorMessages" false))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "valueMainCandidate" false) (mem "executedMainInputs" false) (mem "executedTrees" false))))
(DUse false (UseGroup ("backend" "bc_emit") ((mem "NativeSiteEncoding" true) (mem "emitProgramObjectWithNatives" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "libraryImplFrames" false))))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "nativeNamesOwnedBy" false) (mem "splitCensus" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "buildEmitPlan" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "planPackage" false) (mem "exportRowsFor" false) (mem "importedInstanceKeys" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" true) (mem "runtimeDomain" false))))
(DUse false (UseGroup ("backend" "llvm_emit") ((mem "emitProgramForVmExports" false) (mem "makeEmitInput" false) (mem "withNoInlineFns" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CProgram" true))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "defaultPassConfig" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "Driven" true) (mem "ElabResult" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "externDecls" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("test_process") ((mem "medakaRoot" false) (mem "scratchDir" false) (mem "boundedVerb" false) (mem "boundedVerbSeconds" false) (mem "buildWithGc" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "encodeObject" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocated" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false) (mem "desugarIn" false) (mem "desugarPrelude" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "elaborateModulesWithReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElab" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" false) (mem "PubScheme" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequirement" true) (mem "ManifestSelector" true) (mem "InvocationProtocol" true))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadProgramFilesLocatedE" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "loadErrorMessage" false))))
(DUse false (UseGroup ("driver" "load_records") ((mem "idAndDecls" false) (mem "LoadedDecls" true) (mem "idAndPath" false))))
(DUse false (UseGroup ("driver" "module_trust") ((mem "stdlibOwnership" false))))
(DUse false (UseGroup ("driver" "import_spelling") ((mem "moduleFileOf" false))))
(DUse false (UseGroup ("driver" "module_mint") ((mem "canonicalPathId" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRootOrSelf" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "init" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "lines" false) (mem "startsWith" false) (mem "replaceFirst" false) (mem "trim" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeSig false "scalarKinds" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int")))
(DFunDef false "scalarKinds" () (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LString "Int")) (ELit (LInt 0))) (ETuple (ELit (LString "Float")) (ELit (LInt 1))) (ETuple (ELit (LString "U8")) (ELit (LInt 2))) (ETuple (ELit (LString "U16")) (ELit (LInt 3))) (ETuple (ELit (LString "U32")) (ELit (LInt 4))) (ETuple (ELit (LString "U64")) (ELit (LInt 5))) (ETuple (ELit (LString "I32")) (ELit (LInt 6))) (ETuple (ELit (LString "I64")) (ELit (LInt 7))) (ETuple (ELit (LString "Char")) (ELit (LInt 8))) (ETuple (ELit (LString "Bool")) (ELit (LInt 9))) (ETuple (ELit (LString "String")) (ELit (LInt 10))) (ETuple (ELit (LString "Unit")) (ELit (LInt 11))))))
(DTypeSig false "unitKind" (TyCon "Int"))
(DFunDef false "unitKind" () (ELit (LInt 11)))
(DTypeSig false "scalarKind" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "scalarKind" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TCon" (PVar "name") (PCon "OriginBuiltin")) () (EApp (EApp (EVar "M.get") (EVar "name")) (EVar "scalarKinds"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "scalarKind") (EVar "inner"))) (arm PWild () (EVar "None"))))
(DTypeSig false "checkEntry" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CheckedProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "checkEntry" ((PVar "expected") (PVar "anyMain") (PVar "owner") (PVar "checked")) (EBlock (DoLet false false (PVar "schemes") (EApp (EVar "M.fromList") (EFieldAccess (EVar "checked") "cpSchemes"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "owner")) (EVar "schemes"))) (ELam ((PVar "moduleSchemes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (ELit (LString "main"))) (EApp (EVar "M.fromList") (EVar "moduleSchemes")))) (ELam ((PVar "scheme")) (ELet false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "ty")) (EFieldAccess (EAnnot (EVar "scheme") (TyCon "PubScheme")) "psScheme") (EApp (EVar "scalarKind") (EVar "ty")))))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "expected") (EApp (EVar "Some") (ELit (LInt 0)))) (EBinOp "/=" (EVar "found") (EApp (EVar "Some") (ELit (LInt 0))))) (EApp (EVar "Err") (ELit (LString "VM probe requires main : Int"))) (EMatch (EVar "found") (arm (PCon "Some" (PVar "kind")) () (EApp (EVar "Ok") (EVar "kind"))) (arm (PCon "None") () (EIf (EVar "anyMain") (EApp (EVar "Ok") (EVar "unitKind")) (EApp (EVar "Err") (ELit (LString "VM value probe requires a builtin scalar main result"))))))))))
(DTypeSig true "compileVmInt" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "BytecodeObject") (TyCon "Int")))))))
(DFunDef false "compileVmInt" ((PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "compileVm") (EApp (EVar "Some") (ELit (LInt 0)))) (EListLit)) (EVar "runtime")) (EVar "core")) (EVar "modules"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarProgram" (PVar "object") (PVar "entry") PWild) () (EApp (EVar "Ok") (ETuple (EVar "object") (EVar "entry"))))))))
(DTypeSig true "compileVmScalar" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScalarProgram"))))))
(DFunDef false "compileVmScalar" () (EApp (EApp (EVar "compileVm") (EVar "None")) (EListLit)))
(DTypeSig false "compileVm" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScalarProgram"))))))))
(DFunDef false "compileVm" ((PVar "expected") (PVar "owned") (PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkVm") (EVar "expected")) (EVar "False")) (EVar "owned")) (EVar "runtime")) (EVar "core")) (EVar "modules"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "elab") (PVar "owner") (PVar "entryKey") (PVar "kind")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "compilePreparedVm") (ERecordCreate "VmCompileInput" ((fa "inputRequirement" (EApp (EApp (EVar "CheckedEntry") (EVar "entryKey")) (EVar "HostInvocation"))) (fa "inputOwner" (EVar "owner")) (fa "inputRuntime" (EVar "runtime")) (fa "inputFacts" (EApp (EVar "factsOfElab") (EVar "elab"))) (fa "inputCore" (EFieldAccess (EVar "elab") "erCore")) (fa "inputModules" (EFieldAccess (EVar "elab") "erModules")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "object") (PVar "entry")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ScalarProgram") (EVar "object")) (EVar "entry")) (EVar "kind"))))))))))))
(DTypeSig false "checkVm" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "ElabResult") (TyCon "String") (TyCon "EntryKey") (TyCon "Int"))))))))))
(DFunDef false "checkVm" ((PVar "expected") (PVar "anyMain") (PVar "owned") (PVar "runtime") (PVar "core") (PVar "modules")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "last") (EVar "modules")) (arm (PCon "Some" (PVar "entry")) () (EApp (EVar "Ok") (EVar "entry"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe has no entry module")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "owner") PWild) () (ELet false (PVar "entryKey") (EApp (EApp (EVar "EntryKey") (EVar "owner")) (ELit (LString "main"))) (ELet false (PVar "inputs") (ERecordUpdate (EApp (EApp (EApp (EVar "driveInputsFor") (EVar "None")) (EVar "False")) (EVar "owned")) ((fa "diManifestRequests" (EListLit (EApp (EApp (EVar "ExactEntry") (EVar "entryKey")) (EVar "HostInvocation")))))) (ELet false (PRec "Driven" ((rf "made" (PVar "elab")) (rf "report" None)) true) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "inputs")) (EVar "False")) (EVar "None")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EVar "runtime")) (EVar "core"))) (EVar "modules"))) (ELet false (PVar "errors") (EApp (EVar "reportErrorMessages") (EVar "report")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "errors")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "errors"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "Some" (PVar "checked")) () (EApp (EVar "Ok") (EVar "checked"))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "VM probe requires a checked program")))))) (ELam ((PVar "checked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "checkEntry") (EVar "expected")) (EVar "anyMain")) (EVar "owner")) (EVar "checked"))) (ELam ((PVar "kind")) (EApp (EVar "Ok") (ETuple (EVar "elab") (EVar "owner") (EVar "entryKey") (EVar "kind"))))))))))))))))))
(DTypeSig true "runVmModules" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "runVmModules" ((PVar "runtimePath") (PVar "corePath") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots")))) (ELam ((PVar "loaded")) (ELet false (PVar "modules") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "loaded")) (ELet false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entry")) (EVar "roots")) (EApp (EVar "dirOf") (EVar "corePath"))) (EVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "compileVm") (EVar "None")) (EVar "owned")) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "runtime")))) (EApp (EVar "desugarPrelude") (EApp (EVar "parseLocated") (EVar "core")))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "decls"))) (ETuple (EVar "owner") (EApp (EApp (EVar "desugarIn") (EVar "owner")) (EVar "decls"))))) (EVar "modules")))) (ELam ((PVar "object")) (EApp (EVar "runScalarObject") (EVar "object")))))))))))))
(DTypeSig true "runVmSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "runVmSource" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareVmSource") (EVar "None")) (EVar "runtimePath")) (EVar "corePath")) (EVar "sourcePath"))) (ELam ((PVar "object")) (EApp (EVar "runScalarObject") (EVar "object")))))
(DTypeSig false "prepareVmSource" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScalarProgram"))))))))
(DFunDef false "prepareVmSource" ((PVar "expected") (PVar "runtimePath") (PVar "corePath") (PVar "sourcePath")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "runtimePath"))) (ELam ((PVar "runtime")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "corePath"))) (ELam ((PVar "core")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "sourcePath"))) (ELam ((PVar "source")) (EApp (EApp (EApp (EApp (EApp (EVar "compileVm") (EVar "expected")) (EListLit)) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "runtime")))) (EApp (EVar "desugarPrelude") (EApp (EVar "parseLocated") (EVar "core")))) (EListLit (ETuple (ELit (LString "sample")) (EApp (EApp (EVar "desugarIn") (ELit (LString "sample"))) (EApp (EVar "parseLocated") (EVar "source")))))))))))))
(DTypeSig true "writeVmIntObject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DFunDef false "writeVmIntObject" ((PVar "runtimePath") (PVar "corePath") (PVar "sourcePath") (PVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareVmSource") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "runtimePath")) (EVar "corePath")) (EVar "sourcePath"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarProgram" (PVar "object") (PVar "entry") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "output")) (EApp (EVar "B.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "entry")))))))))))
(DTypeSig true "printVmResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "printVmResult" ((PCon "Ok" (PVar "value"))) (EApp (EDictApp "println") (EVar "value")))
(DFunDef false "printVmResult" ((PCon "Err" (PVar "reason"))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "reason"))) (DoExpr (EApp (EVar "exit") (ELit (LInt 1))))))
(DData Public "SplitRun" () ((variant "SplitRun" (ConNamed (field "output" (TyCon "String")) (field "errorOutput" (TyCon "String")) (field "exitCode" (TyCon "Int")) (field "linkedRows" (TyCon "Int")) (field "crossable" (TyCon "Int")) (field "libraryFrames" (TyCon "Int"))))) ())
(DData Public "SplitMode" () ((variant "PreludeFree" (ConPos)) (variant "WithPrelude" (ConPos))) ())
(DTypeSig false "libraryKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "libraryKey" ((PVar "deps") (PVar "roots") (PVar "lib")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "lib")) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "file"))) (arm (PCon "None") () (EVar "lib"))))
(DTypeSig true "runVmSplit" (TyFun (TyCon "SplitMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "SplitRun"))))))))
(DFunDef false "runVmSplit" ((PVar "mode") (PVar "libs") (PVar "entryPath") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib/runtime.mdk"))))) (ELam ((PVar "runtimeSource")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib/core.mdk"))))) (ELam ((PVar "coreSource")) (ELet false (PVar "catalog") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "filter") (EApp (EVar "startsWith") (ELit (LString "export extern data ")))) (EApp (EVar "lines") (EVar "coreSource")))) (ELet false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib")))) (EVar "entryPath")) (ELet false (PVar "roots") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EListLit (EVar "home"))) (arm (PCon "WithPrelude") () (EListLit (EVar "home") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EVar "loadProgramFilesLocatedE") (ELam (PWild) (EVar "None"))) (EVar "entryPath")) (EVar "roots")))) (ELam ((PVar "loaded")) (ELet false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home"))) (ELet false (PVar "libKeys") (EApp (EApp (EMethodRef "map") (ELam ((PVar "lib")) (ETuple (EVar "lib") (EApp (EApp (EApp (EVar "libraryKey") (EVar "deps")) (EVar "roots")) (EVar "lib"))))) (EVar "libs")) (ELet false (PVar "unknown") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "key"))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "modId") (EVar "key")))) (EVar "loaded"))))) (EVar "libKeys")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "unknown") (arm (PList) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCons (PTuple (PVar "lib") PWild) PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "library ")) (EApp (EVar "$core.display") (EVar "lib"))) (ELit (LString " is not a module of the program"))))))) (ELam (PWild) (ELet false (PVar "runtime") (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "runtimeSource"))) (ELet false (PVar "core") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EVar "catalog")))) (arm (PCon "WithPrelude") () (EApp (EVar "desugarPrelude") (EApp (EVar "parseLocated") (EVar "coreSource"))))) (ELet false (PVar "nativeLibs") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "libKeys"))) (arm (PCon "WithPrelude") () (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EListLit (EFieldAccess (EVar "m") "modId")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EVar "loaded"))))))) (ELet false (PVar "modules") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "loaded")) (ELet false (PTuple PWild (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entryPath")) (EVar "roots")) (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib")))) (EVar "modules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkVm") (EVar "None")) (EVar "True")) (EVar "owned")) (EVar "runtime")) (EVar "core")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "decls"))) (ETuple (EVar "name") (EApp (EApp (EVar "desugarIn") (EVar "name")) (EVar "decls"))))) (EVar "modules")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "elab") (PVar "owner") PWild (PVar "kind")) () (ELet false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EVar "lowerPreparedVm") (EVar "defaultPassConfig")) (EVar "owner")) (EApp (EVar "factsOfElab") (EVar "elab"))) (EFieldAccess (EVar "elab") "erCore")) (EFieldAccess (EVar "elab") "erModules")) (ELet false (PCon "CProgram" (PVar "binds") PWild PWild PWild PWild (PVar "declared")) (EVar "program") (ELet false (PVar "domain") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EVar "PreludeFreeRuntime")) (arm (PCon "WithPrelude") () (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime"))))) (ELet false (PVar "allDecls") (EBinOp "++" (EFieldAccess (EVar "elab") "erCore") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "elab") "erModules"))) (ELet false (PVar "input") (EMatch (EVar "mode") (arm (PCon "PreludeFree") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EVar "RawUnchecked")) (EVar "domain")) (EListLit)) (ELit (LInt 0))) (EListLit)) (EListLit)) (ELit (LString "")))) (arm (PCon "WithPrelude") () (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "allDecls"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EVar "RawUnchecked")) (EVar "domain")) (EApp (EVar "ctorFieldTypeNames") (EVar "allDecls"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EVar "entryPath"))))) (ELet false (PVar "plan") (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "LlvmBackend")) (EVar "domain")) (EVar "program")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "join") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EVar "plan")) (EVar "program")))) (ELam ((PVar "package")) (ELet false (PVar "rows") (EApp (EMethodRef "length") (EApp (EApp (EVar "exportRowsFor") (EVar "nativeLibs")) (EVar "package"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "importedInstanceKeys") (EVar "nativeLibs")) (EVar "package")) (EVar "program"))) (ELam ((PVar "importedKeys")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitProgramForVmExports") (EVar "nativeLibs")) (EVar "input")) (EVar "plan")) (EVar "program"))) (ELam ((PVar "nativeText")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProgramObjectWithNatives") (EVar "PackedStarts")) (EApp (EApp (EApp (EVar "nativeNamesOwnedBy") (EVar "nativeLibs")) (EVar "declared")) (EVar "binds"))) (EVar "importedKeys")) (EVar "RawUnchecked")) (EVar "owner")) (EVar "program")) (EApp (EApp (EApp (EVar "buildEmitPlan") (EVar "VmBackend")) (EApp (EVar "runtimeDomain") (EApp (EVar "externDecls") (EVar "runtime")))) (EVar "program"))))) (ELam ((PVar "object")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "entryIndex") (EVar "owner")) (EVar "declared")) (EFieldAccess (EVar "object") "functions"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "encodeObject") (EVar "object")))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "scratchDir") (ELit LUnit))) (ELam ((PVar "dir")) (ELet false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildAndRunSplit") (EApp (EVar "medakaRoot") (ELit LUnit))) (EVar "dir")) (EApp (EVar "splitOptLevel") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "@mdk_program_main("))) (ELit (LString "@unused_program_main("))) (EVar "nativeText"))) (EVar "bytes")) (EVar "entry")) (EVar "kind")) (EVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "releaseScratch") (EApp (EVar "splitKeep") (ELit LUnit))) (EVar "dir")) (EVar "entry")) (EVar "kind"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") (PVar "output") (PVar "errorOutput")) () (ELet false (PVar "census") (EApp (EApp (EVar "splitCensus") (EVar "nativeLibs")) (EVar "program")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "SplitRun") (EVar "output")) (EVar "errorOutput")) (EVar "code")) (EVar "rows")) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EApp (EApp (EDictApp "elem") (EApp (EVar "fst") (EVar "c"))) (EListLit (ELit (LString "C1")) (ELit (LString "C2")))))) (EVar "census"))))) (EApp (EApp (EApp (EVar "libraryImplFrames") (EVar "nativeLibs")) (EVar "program")) (EVar "object")))))))))))))))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "splitOptLevel" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "splitOptLevel" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SPLIT_OPT"))) (arm (PCon "Some" (PVar "level")) () (EIf (EBinOp "==" (EVar "level") (ELit (LString ""))) (ELit (LString "-O0")) (EVar "level"))) (arm (PCon "None") () (ELit (LString "-O0")))))
(DTypeSig false "splitKeep" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "splitKeep" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_SPLIT_KEEP"))) (arm (PCon "Some" (PVar "flag")) () (EBinOp "/=" (EVar "flag") (ELit (LString "")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "releaseScratch" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Exec" "IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "releaseScratch" ((PVar "keep") (PVar "dir") (PVar "entry") (PVar "kind")) (EIf (EVar "keep") (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "split command: ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/split "))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/sample.bco "))) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EVar "removeScratch") (EVar "dir"))))
(DTypeSig false "removeScratch" (TyFun (TyCon "String") (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeScratch" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedVerb") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (EVar "dir")))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "buildAndRunSplit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "B.Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))))))))
(DFunDef false "buildAndRunSplit" ((PVar "root") (PVar "dir") (PVar "optLevel") (PVar "nativeText") (PVar "bytes") (PVar "entry") (PVar "kind") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EBinOp "++" (EVar "dir") (ELit (LString "/native.ll")))) (EVar "nativeText"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EBinOp "++" (EVar "dir") (ELit (LString "/sample.bco")))) (EApp (EVar "B.toArray") (EVar "bytes")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "buildWithGc") (ELit (LInt 300))) (ELit (LString "vm-split"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "-std=c11")) (EVar "optLevel") (ELit (LString "-pthread")) (ELit (LString "-Wno-override-module")) (EBinOp "++" (EBinOp "++" (ELit (LString "-I")) (EVar "root")) (ELit (LString "/runtime"))) (EBinOp "++" (EVar "root") (ELit (LString "/test/vm/split_run.c"))) (EBinOp "++" (EVar "dir") (ELit (LString "/native.ll")))) (EApp (EVar "hostSources") (EVar "root"))) (EListLit (ELit (LString "-o")) (EBinOp "++" (EVar "dir") (ELit (LString "/split"))))))) (ELam ((PVar "built")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "built") (arm (PTuple (PLit (LInt 0)) PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PTuple (PVar "code") (PVar "out") (PVar "err")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "split build failed (")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))))) (ELam (PWild) (EApp (EApp (EVar "boundedVerb") (EBinOp "++" (EVar "dir") (ELit (LString "/split")))) (EBinOp "++" (EListLit (EBinOp "++" (EVar "dir") (ELit (LString "/sample.bco"))) (EApp (EMethodRef "display") (EVar "entry")) (EApp (EMethodRef "display") (EVar "kind"))) (EVar "arguments"))))))))))))
(DTypeSig false "hostSources" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hostSources" ((PVar "root")) (EBinOp "++" (EApp (EVar "vmRuntimeSources") (EVar "root")) (EListLit (EBinOp "++" (EVar "root") (ELit (LString "/runtime/medaka_rt.c"))) (EBinOp "++" (EVar "root") (ELit (LString "/runtime/medaka_process.c"))) (EBinOp "++" (EVar "root") (ELit (LString "/runtime/medaka_stdio.c"))))))
(DTypeSig false "vmRuntimeSources" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "vmRuntimeSources" ((PVar "root")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "file")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/runtime/vm/"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ".c"))))) (EListLit (ELit (LString "interp")) (ELit (LString "leaf")) (ELit (LString "link")) (ELit (LString "stack")) (ELit (LString "value")) (ELit (LString "integer")) (ELit (LString "closure")) (ELit (LString "native")) (ELit (LString "exports")) (ELit (LString "package")) (ELit (LString "session")) (ELit (LString "budget")) (ELit (LString "apply")) (ELit (LString "number")) (ELit (LString "dictionary")) (ELit (LString "constructor")) (ELit (LString "externs")) (ELit (LString "enter")))))
(DData Public "PackageRun" () ((variant "PackageRun" (ConNamed (field "programOutput" (TyCon "String")) (field "programErrors" (TyCon "String")) (field "programStatus" (TyCon "Int")) (field "links" (TyCon "LinkCounts"))))) ())
(DTypeSig true "buildPackageHost" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "buildPackageHost" ((PVar "packageLl")) (ELet false (PVar "root") (EApp (EVar "medakaRoot") (ELit LUnit)) (ELet false (PVar "optLevel") (EApp (EVar "splitOptLevel") (ELit LUnit)) (ELet false (PVar "host") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "packageLl"))) (ELit (LString ".host"))) (EApp (EVar "$core.display") (EVar "optLevel"))) (ELit (LString ""))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hostIsStale") (EVar "root")) (EVar "packageLl")) (EVar "host"))) (ELam ((PVar "stale")) (EIf (EApp (EVar "not") (EVar "stale")) (EApp (EVar "Ok") (EVar "host")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedVerb") (ELit (LString "mktemp"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "host"))) (ELit (LString ".XXXXXX")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") (PVar "made") (PVar "err")) () (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mktemp exited ")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "")))))) (ELam (PWild) (ELet false (PVar "building") (EApp (EVar "trim") (EVar "made")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "buildWithGc") (ELit (LInt 600))) (ELit (LString "vm-package-host"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "-std=c11")) (EVar "optLevel") (ELit (LString "-pthread")) (ELit (LString "-Wno-override-module")) (EBinOp "++" (EBinOp "++" (ELit (LString "-I")) (EVar "root")) (ELit (LString "/runtime"))) (EBinOp "++" (EVar "root") (ELit (LString "/test/vm/package_run.c"))) (EVar "packageLl")) (EApp (EVar "hostSources") (EVar "root"))) (EListLit (ELit (LString "-o")) (EVar "building"))))) (ELam ((PVar "built")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "built") (arm (PTuple (PLit (LInt 0)) PWild PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PTuple (PVar "status") (PVar "out") (PVar "err")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "package host build failed (")) (EApp (EVar "$core.display") (EVar "status"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EVar "out"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedVerb") (ELit (LString "mv"))) (EListLit (EVar "building") (EVar "host")))) (ELam (PWild) (EApp (EVar "Ok") (EVar "host"))))))))))))))))))))))
(DTypeSig false "hostIsStale" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Exec" "FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))))
(DFunDef false "hostIsStale" ((PVar "root") (PVar "packageLl") (PVar "host")) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "host"))) (EApp (EVar "Ok") (EVar "True")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedVerb") (ELit (LString "find"))) (EListLit (EVar "packageLl") (EBinOp "++" (EVar "root") (ELit (LString "/runtime"))) (EBinOp "++" (EVar "root") (ELit (LString "/test/vm/package_run.c"))) (EBinOp "++" (EVar "root") (ELit (LString "/test/vm/split_run.c"))) (ELit (LString "-newer")) (EVar "host") (ELit (LString "-print")) (ELit (LString "-quit"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "newer") PWild) () (EApp (EVar "Ok") (EBinOp "/=" (EApp (EVar "trim") (EVar "newer")) (ELit (LString ""))))))))))
(DTypeSig true "runVmPackage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageRun"))))))))
(DFunDef false "runVmPackage" ((PVar "entryPath") (PVar "host") (PVar "interfacePath") (PVar "arguments")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "interfacePath"))) (ELam ((PVar "interfaceText")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeInterfaceWithDigest") (EVar "interfaceText"))) (ELam ((PVar "package")) (ELet false (PVar "stdlibRoot") (EBinOp "++" (EApp (EVar "medakaRoot") (ELit LUnit)) (ELit (LString "/stdlib"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EVar "stdlibRoot") (ELit (LString "/runtime.mdk"))))) (ELam ((PVar "rsrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EBinOp "++" (EVar "stdlibRoot") (ELit (LString "/core.mdk"))))) (ELam ((PVar "csrc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "stdlibFingerprint") (EVar "stdlibRoot")) (EVar "rsrc")) (EVar "csrc"))) (ELam ((PVar "fingerprint")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "frontGate") (EVar "False")) (EVar "stdlibRoot")) (EVar "rsrc")) (EVar "csrc")) (EVar "entryPath"))) (ELam ((PVar "front")) (ELet false (PVar "roots") (EFieldAccess (EVar "front") "fgRoots") (ELet false (PVar "loaded") (EFieldAccess (EVar "front") "fgMods") (ELet false (PVar "modules") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "loaded")) (ELet false (PTuple (PVar "flat") (PVar "owned")) (EApp (EApp (EApp (EApp (EVar "stdlibOwnership") (EVar "entryPath")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "modules")) (ELet false (PVar "inputs") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "preludeDriveInputs") (EUnOp "!" (EVar "selectedProfile"))) (EVar "rsrc")) (EVar "csrc")) (EDictApp "flat")) (EVar "owned")) (EApp (EApp (EVar "siblingPairsOf") (EVar "roots")) (EVar "loaded"))) (ELet false (PVar "runtime") (EApp (EVar "resolvedRuntime") (EFieldAccess (EVar "front") "fgResolved")) (ELet false (PVar "core") (EApp (EVar "resolvedCore") (EFieldAccess (EVar "front") "fgResolved")) (ELet false (PVar "desugared") (EApp (EVar "resolvedModules") (EFieldAccess (EVar "front") "fgResolved")) (ELet false (PVar "driver") (EApp (EApp (EVar "EntryKey") (ELit (LString "async"))) (ELit (LString "runMain"))) (ELet false (PRec "Driven" ((rf "made" (PVar "elab")) (rf "report" None) (rf "outputs" None)) false) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EApp (EApp (EApp (EVar "executedMainInputs") (EVar "inputs")) (EVar "driver")) (EVar "desugared"))) (EApp (EApp (EVar "valueMainCandidate") (EVar "core")) (EVar "desugared"))) (EApp (EVar "Some") (ELit (LString "runMain")))) (EFieldAccess (EVar "front") "fgResolved")) (ELet false (PVar "errors") (EApp (EVar "reportErrorMessages") (EVar "report")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "errors")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "errors"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "executedTrees") (EFieldAccess (EVar "outputs") "doEntryOutcome")) (EVar "driver")) (ETuple (EVar "core") (EVar "desugared"))) (ETuple (EFieldAccess (EVar "elab") "erCore") (EFieldAccess (EVar "elab") "erModules")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "executedCore") (PVar "executedModules")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "prepareExternalVm") (EVar "package")) (EVar "fingerprint")) (EVar "stdlibRoot")) (ERecordCreate "RunProgram" ((fa "paths" (EApp (EApp (EMethodRef "map") (EVar "idAndPath")) (EVar "loaded"))) (fa "outputs" (EVar "outputs")) (fa "runtime" (EVar "runtime")) (fa "facts" (EApp (EVar "factsOfElab") (EVar "elab"))) (fa "core" (EVar "executedCore")) (fa "modules" (EVar "executedModules")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "prepared") (PVar "counts")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "scratchDir") (ELit LUnit))) (ELam ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/program.bco")))) (EApp (EVar "B.toArray") (EFieldAccess (EVar "prepared") "bytes")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "boundedVerbSeconds") (ELit (LInt 300))) (EVar "host")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/program.bco"))) (EApp (EMethodRef "display") (EFieldAccess (EVar "prepared") "entry")) (EApp (EMethodRef "display") (EVar "unitKind"))) (EVar "arguments")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") (PVar "out") (PVar "err")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeScratch") (EVar "dir"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "PackageRun") (EVar "out")) (EVar "err")) (EVar "code")) (EVar "counts"))))))))))))))))))))))))))))))))))))))))))))))))
