# META
source_lines=200
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/probe_backend.mdk — how one `medaka test` probe is built and
-- run for one engine.
--
-- The probe modules (`native_doctest.mdk`, `native_test_decls.mdk`,
-- `native_props.mdk`, `native_probe.mdk`) write one probe source per arm; this
-- module is the only place that knows what building and running it means for
-- a backend.  The native backend links the probe with clang and runs the
-- binary; the wasm backend builds it for `wasmgc/node` and runs it under
-- `node <root>/test/wasm/run.js`, with the same environment assignments ahead
-- of the command, so the probe reads the same seed and section selector.

import driver.build_cmd.{
  BuildPaths,
  BuildOptions,
  BuildReport,
  buildErr,
  buildOk,
  defaultMedakaRoot,
  ppBuildReport,
  runBuildNativeRoots,
  runBuildWasmRoots,
  toolReachable,
  wasmEmitterMissing,
  wasmEmitterUnset,
  wasmToolsRemedy,
}
import tools.probe_transcript.{runUnderSeed}
import tools.doctest.{Engine(..), engineName}
import support.path.{joinPath}
import support.util.{envOr}
import string.{replaceAll}

public export data ProbeBackend =
  | NativeProbe
  | WasmProbe
  | VmProbe
  deriving (Eq, Debug)

-- The backend a compiled engine builds its probes with; the interpreter builds
-- none.
export
probeBackendOf : Engine -> Option ProbeBackend
probeBackendOf EngInterp = None
probeBackendOf EngNative = Some NativeProbe
probeBackendOf EngWasm = Some WasmProbe
probeBackendOf EngVm = Some VmProbe

-- The engine a backend serves; [probeBackendOf]'s inverse.
probeEngine : ProbeBackend -> Engine
probeEngine NativeProbe = EngNative
probeEngine WasmProbe = EngWasm
probeEngine VmProbe = EngVm

-- The word a row's text and engine tag use for the backend that produced it
-- ("native" or "wasm"), the one `medaka test` prints beside the row.
export
probeLabel : ProbeBackend -> String
probeLabel backend = engineName (probeEngine backend)

-- Build the probe entry `paths.bpInput` to `paths.bpOut` in the scratch dir
-- [tmpDir].
export
buildProbe : ProbeBackend ->
  BuildPaths ->
  String ->
  BuildOptions ->
  <IO> Result BuildReport BuildReport
buildProbe NativeProbe paths tmpDir options =
  runBuildNativeRoots paths tmpDir options
buildProbe WasmProbe paths tmpDir options =
  runBuildWasmRoots paths tmpDir options
buildProbe VmProbe paths _ options = match options.boRealTarget
  None => buildErr "VM test probe has no source target"
  Some target =>
    let argv =
      probeEnv paths
        ++ [
          "MEDAKA_STRICT=1",
          paths.bpMedaka,
          "test",
          "--vm-probe",
          "build",
          paths.bpInput,
          paths.bpOut,
          target,
        ]
        ++ options.boExtraRoots
    match runUnderSeed argv
      Err reason => buildErr reason
      Ok (0, _, _) => buildOk paths.bpOut
      Ok (_, out, err) => buildErr (err ++ out)

-- Run the probe built to `paths.bpOut` with the run's seed, the environment the
-- probe's own spawns read (`probeEnv`) and the [extra] assignments after it.
export
runProbe : ProbeBackend ->
  BuildPaths ->
  List String ->
  <IO> Result String (Int, String, String)
runProbe backend paths extra =
  let env = probeEnv paths
  runUnderSeed (probeRunArgv backend paths (env ++ extra))

-- The probe's own spawns (`test_process.medakaBin`) read `MEDAKA`,
-- `MEDAKA_ROOT` and `MEDAKA_EMITTER` from its environment; an unset emitter
-- resolves to `<root>/medaka_emitter`.
probeEnv : BuildPaths -> <IO> List String
probeEnv paths = [
  "MEDAKA_ROOT=" ++ paths.bpRoot,
  "MEDAKA=" ++ paths.bpMedaka,
  "MEDAKA_EMITTER="
    ++ envOr "MEDAKA_EMITTER" (joinPath paths.bpRoot "medaka_emitter"),
]

-- The `env` argument list after the seed assignment: the assignments, then the
-- command.  [root] is the medaka checkout the wasm host script is read from.
probeRunArgv : ProbeBackend -> BuildPaths -> List String -> List String
probeRunArgv NativeProbe paths assignments = assignments ++ [paths.bpOut]
probeRunArgv WasmProbe paths assignments =
  assignments ++ ["node", wasmHostScript paths.bpRoot, paths.bpOut]
probeRunArgv VmProbe paths assignments =
  assignments ++ [paths.bpMedaka, "test", "--vm-probe", "run", paths.bpOut]

-- How a build failure names the backend: "could not build <file> <this>".
export
probeBuiltHow : ProbeBackend -> String
probeBuiltHow NativeProbe = "natively"
probeBuiltHow WasmProbe = "for wasmgc/node"
probeBuiltHow VmProbe = "for the VM"

-- The sentence a probe build failure opens a test runner's error with: the
-- report of building `paths.bpInput` for [backend], which names [target], the
-- file the user gave.  The probe is a copy in a scratch directory that is gone
-- when the run ends, so every spelling of its path in the report is rewritten
-- to [target]; a position after the path is the probe's and is kept as printed.
export
probeBuildFailure : ProbeBackend ->
  BuildPaths ->
  String ->
  BuildReport ->
  String
probeBuildFailure backend paths target rep =
  "could not build \{target} \{probeBuiltHow backend}\n\{replaceAll paths.bpInput target (ppBuildReport rep)}"

-- Every tool the backend needs, checked before any build.  The native build
-- reports its own missing tools.
export
probeBackendReady : ProbeBackend -> <IO> Result String Unit
probeBackendReady NativeProbe = Ok ()
probeBackendReady VmProbe = Ok ()
probeBackendReady WasmProbe =
  let emitter = envOr "MEDAKA_WASM_EMITTER" ""
  let script = wasmHostScript (probeRoot ())
  wasmReadiness WasmPieces {
    wpEmitter = if emitter == "" then None else Some emitter,
    wpEmitterFound = fileExists emitter,
    wpWasmTools = toolReachable "wasm-tools",
    wpNode = toolReachable "node",
    wpScript = script,
    wpScriptFound = fileExists script,
  }

-- What the wasm backend found on this machine.  [wpEmitter] is the
-- `MEDAKA_WASM_EMITTER` path, `None` when it is unset.
data WasmPieces = WasmPieces {
  wpEmitter : Option String,
  wpEmitterFound : Bool,
  wpWasmTools : Bool,
  wpNode : Bool,
  wpScript : String,
  wpScriptFound : Bool,
}

-- The first missing piece, as the sentence that says how to supply it.
wasmReadiness : WasmPieces -> Result String Unit
wasmReadiness pieces = match pieces.wpEmitter
  None => Err (wasmEmitterUnset "--engines wasm")
  Some emitter =>
    if not pieces.wpEmitterFound then
      Err (wasmEmitterMissing emitter)
    else
      wasmToolsReadiness pieces

wasmToolsReadiness : WasmPieces -> Result String Unit
wasmToolsReadiness pieces
  | not pieces.wpWasmTools =
    Err "--engines wasm needs wasm-tools on PATH; \{wasmToolsRemedy}"
  | not pieces.wpNode =
    Err
      "--engines wasm runs each probe under node, which is not on PATH; install Node 24 or later"
  | not pieces.wpScriptFound =
    Err
      "--engines wasm needs the wasm host script \{pieces.wpScript}; set MEDAKA_ROOT to a medaka checkout"
  | otherwise = Ok ()

wasmHostScript : String -> String
wasmHostScript root = joinPath root "test/wasm/run.js"

probeRoot : Unit -> <IO> String
probeRoot _ = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "BuildPaths" false) (mem "BuildOptions" false) (mem "BuildReport" false) (mem "buildErr" false) (mem "buildOk" false) (mem "defaultMedakaRoot" false) (mem "ppBuildReport" false) (mem "runBuildNativeRoots" false) (mem "runBuildWasmRoots" false) (mem "toolReachable" false) (mem "wasmEmitterMissing" false) (mem "wasmEmitterUnset" false) (mem "wasmToolsRemedy" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "runUnderSeed" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true) (mem "engineName" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "replaceAll" false))))
(DData Public "ProbeBackend" () ((variant "NativeProbe" (ConPos)) (variant "WasmProbe" (ConPos)) (variant "VmProbe" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProbeBackend")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NativeProbe") (PCon "NativeProbe")) () (EVar "True")) (arm (PTuple (PCon "WasmProbe") (PCon "WasmProbe")) () (EVar "True")) (arm (PTuple (PCon "VmProbe") (PCon "VmProbe")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProbeBackend")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeProbe") () (ELit (LString "NativeProbe"))) (arm (PCon "WasmProbe") () (ELit (LString "WasmProbe"))) (arm (PCon "VmProbe") () (ELit (LString "VmProbe")))))))
(DTypeSig true "probeBackendOf" (TyFun (TyCon "Engine") (TyApp (TyCon "Option") (TyCon "ProbeBackend"))))
(DFunDef false "probeBackendOf" ((PCon "EngInterp")) (EVar "None"))
(DFunDef false "probeBackendOf" ((PCon "EngNative")) (EApp (EVar "Some") (EVar "NativeProbe")))
(DFunDef false "probeBackendOf" ((PCon "EngWasm")) (EApp (EVar "Some") (EVar "WasmProbe")))
(DFunDef false "probeBackendOf" ((PCon "EngVm")) (EApp (EVar "Some") (EVar "VmProbe")))
(DTypeSig false "probeEngine" (TyFun (TyCon "ProbeBackend") (TyCon "Engine")))
(DFunDef false "probeEngine" ((PCon "NativeProbe")) (EVar "EngNative"))
(DFunDef false "probeEngine" ((PCon "WasmProbe")) (EVar "EngWasm"))
(DFunDef false "probeEngine" ((PCon "VmProbe")) (EVar "EngVm"))
(DTypeSig true "probeLabel" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "probeLabel" ((PVar "backend")) (EApp (EVar "engineName") (EApp (EVar "probeEngine") (EVar "backend"))))
(DTypeSig true "buildProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "buildProbe" ((PCon "NativeProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildNativeRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DFunDef false "buildProbe" ((PCon "WasmProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildWasmRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DFunDef false "buildProbe" ((PCon "VmProbe") (PVar "paths") PWild (PVar "options")) (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "None") () (EApp (EVar "buildErr") (ELit (LString "VM test probe has no source target")))) (arm (PCon "Some" (PVar "target")) () (EBlock (DoLet false false (PVar "argv") (EBinOp "++" (EBinOp "++" (EApp (EVar "probeEnv") (EVar "paths")) (EListLit (ELit (LString "MEDAKA_STRICT=1")) (EFieldAccess (EVar "paths") "bpMedaka") (ELit (LString "test")) (ELit (LString "--vm-probe")) (ELit (LString "build")) (EFieldAccess (EVar "paths") "bpInput") (EFieldAccess (EVar "paths") "bpOut") (EVar "target"))) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoExpr (EMatch (EApp (EVar "runUnderSeed") (EVar "argv")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "buildErr") (EVar "reason"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "buildOk") (EFieldAccess (EVar "paths") "bpOut"))) (arm (PCon "Ok" (PTuple PWild (PVar "out") (PVar "err"))) () (EApp (EVar "buildErr") (EBinOp "++" (EVar "err") (EVar "out"))))))))))
(DTypeSig true "runProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "runProbe" ((PVar "backend") (PVar "paths") (PVar "extra")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "probeEnv") (EVar "paths"))) (DoExpr (EApp (EVar "runUnderSeed") (EApp (EApp (EApp (EVar "probeRunArgv") (EVar "backend")) (EVar "paths")) (EBinOp "++" (EVar "env") (EVar "extra")))))))
(DTypeSig false "probeEnv" (TyFun (TyCon "BuildPaths") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "probeEnv" ((PVar "paths")) (EListLit (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EFieldAccess (EVar "paths") "bpRoot")) (EBinOp "++" (ELit (LString "MEDAKA=")) (EFieldAccess (EVar "paths") "bpMedaka")) (EBinOp "++" (ELit (LString "MEDAKA_EMITTER=")) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "medaka_emitter")))))))
(DTypeSig false "probeRunArgv" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "probeRunArgv" ((PCon "NativeProbe") (PVar "paths") (PVar "assignments")) (EBinOp "++" (EVar "assignments") (EListLit (EFieldAccess (EVar "paths") "bpOut"))))
(DFunDef false "probeRunArgv" ((PCon "WasmProbe") (PVar "paths") (PVar "assignments")) (EBinOp "++" (EVar "assignments") (EListLit (ELit (LString "node")) (EApp (EVar "wasmHostScript") (EFieldAccess (EVar "paths") "bpRoot")) (EFieldAccess (EVar "paths") "bpOut"))))
(DFunDef false "probeRunArgv" ((PCon "VmProbe") (PVar "paths") (PVar "assignments")) (EBinOp "++" (EVar "assignments") (EListLit (EFieldAccess (EVar "paths") "bpMedaka") (ELit (LString "test")) (ELit (LString "--vm-probe")) (ELit (LString "run")) (EFieldAccess (EVar "paths") "bpOut"))))
(DTypeSig true "probeBuiltHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "probeBuiltHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "probeBuiltHow" ((PCon "WasmProbe")) (ELit (LString "for wasmgc/node")))
(DFunDef false "probeBuiltHow" ((PCon "VmProbe")) (ELit (LString "for the VM")))
(DTypeSig true "probeBuildFailure" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildReport") (TyCon "String"))))))
(DFunDef false "probeBuildFailure" ((PVar "backend") (PVar "paths") (PVar "target") (PVar "rep")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not build ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "probeBuiltHow") (EVar "backend")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (EFieldAccess (EVar "paths") "bpInput")) (EVar "target")) (EApp (EVar "ppBuildReport") (EVar "rep"))))) (ELit (LString ""))))
(DTypeSig true "probeBackendReady" (TyFun (TyCon "ProbeBackend") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "probeBackendReady" ((PCon "NativeProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "VmProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "WasmProbe")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "script") (EApp (EVar "wasmHostScript") (EApp (EVar "probeRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "wasmReadiness") (ERecordCreate "WasmPieces" ((fa "wpEmitter" (EIf (EBinOp "==" (EVar "emitter") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "emitter")))) (fa "wpEmitterFound" (EApp (EVar "fileExists") (EVar "emitter"))) (fa "wpWasmTools" (EApp (EVar "toolReachable") (ELit (LString "wasm-tools")))) (fa "wpNode" (EApp (EVar "toolReachable") (ELit (LString "node")))) (fa "wpScript" (EVar "script")) (fa "wpScriptFound" (EApp (EVar "fileExists") (EVar "script")))))))))
(DData Private "WasmPieces" () ((variant "WasmPieces" (ConNamed (field "wpEmitter" (TyApp (TyCon "Option") (TyCon "String"))) (field "wpEmitterFound" (TyCon "Bool")) (field "wpWasmTools" (TyCon "Bool")) (field "wpNode" (TyCon "Bool")) (field "wpScript" (TyCon "String")) (field "wpScriptFound" (TyCon "Bool"))))) ())
(DTypeSig false "wasmReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmReadiness" ((PVar "pieces")) (EMatch (EFieldAccess (EVar "pieces") "wpEmitter") (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "wasmEmitterUnset") (ELit (LString "--engines wasm"))))) (arm (PCon "Some" (PVar "emitter")) () (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpEmitterFound")) (EApp (EVar "Err") (EApp (EVar "wasmEmitterMissing") (EVar "emitter"))) (EApp (EVar "wasmToolsReadiness") (EVar "pieces"))))))
(DTypeSig false "wasmToolsReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmToolsReadiness" ((PVar "pieces")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpWasmTools")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs wasm-tools on PATH; ")) (EApp (EVar "$core.display") (EVar "wasmToolsRemedy"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpNode")) (EApp (EVar "Err") (ELit (LString "--engines wasm runs each probe under node, which is not on PATH; install Node 24 or later"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpScriptFound")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs the wasm host script ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pieces") "wpScript"))) (ELit (LString "; set MEDAKA_ROOT to a medaka checkout")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "wasmHostScript" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmHostScript" ((PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/wasm/run.js"))))
(DTypeSig false "probeRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "probeRoot" (PWild) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "BuildPaths" false) (mem "BuildOptions" false) (mem "BuildReport" false) (mem "buildErr" false) (mem "buildOk" false) (mem "defaultMedakaRoot" false) (mem "ppBuildReport" false) (mem "runBuildNativeRoots" false) (mem "runBuildWasmRoots" false) (mem "toolReachable" false) (mem "wasmEmitterMissing" false) (mem "wasmEmitterUnset" false) (mem "wasmToolsRemedy" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "runUnderSeed" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true) (mem "engineName" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "replaceAll" false))))
(DData Public "ProbeBackend" () ((variant "NativeProbe" (ConPos)) (variant "WasmProbe" (ConPos)) (variant "VmProbe" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProbeBackend")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NativeProbe") (PCon "NativeProbe")) () (EVar "True")) (arm (PTuple (PCon "WasmProbe") (PCon "WasmProbe")) () (EVar "True")) (arm (PTuple (PCon "VmProbe") (PCon "VmProbe")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProbeBackend")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeProbe") () (ELit (LString "NativeProbe"))) (arm (PCon "WasmProbe") () (ELit (LString "WasmProbe"))) (arm (PCon "VmProbe") () (ELit (LString "VmProbe")))))))
(DTypeSig true "probeBackendOf" (TyFun (TyCon "Engine") (TyApp (TyCon "Option") (TyCon "ProbeBackend"))))
(DFunDef false "probeBackendOf" ((PCon "EngInterp")) (EVar "None"))
(DFunDef false "probeBackendOf" ((PCon "EngNative")) (EApp (EVar "Some") (EVar "NativeProbe")))
(DFunDef false "probeBackendOf" ((PCon "EngWasm")) (EApp (EVar "Some") (EVar "WasmProbe")))
(DFunDef false "probeBackendOf" ((PCon "EngVm")) (EApp (EVar "Some") (EVar "VmProbe")))
(DTypeSig false "probeEngine" (TyFun (TyCon "ProbeBackend") (TyCon "Engine")))
(DFunDef false "probeEngine" ((PCon "NativeProbe")) (EVar "EngNative"))
(DFunDef false "probeEngine" ((PCon "WasmProbe")) (EVar "EngWasm"))
(DFunDef false "probeEngine" ((PCon "VmProbe")) (EVar "EngVm"))
(DTypeSig true "probeLabel" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "probeLabel" ((PVar "backend")) (EApp (EVar "engineName") (EApp (EVar "probeEngine") (EVar "backend"))))
(DTypeSig true "buildProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "buildProbe" ((PCon "NativeProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildNativeRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DFunDef false "buildProbe" ((PCon "WasmProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildWasmRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DFunDef false "buildProbe" ((PCon "VmProbe") (PVar "paths") PWild (PVar "options")) (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "None") () (EApp (EVar "buildErr") (ELit (LString "VM test probe has no source target")))) (arm (PCon "Some" (PVar "target")) () (EBlock (DoLet false false (PVar "argv") (EBinOp "++" (EBinOp "++" (EApp (EVar "probeEnv") (EVar "paths")) (EListLit (ELit (LString "MEDAKA_STRICT=1")) (EFieldAccess (EVar "paths") "bpMedaka") (ELit (LString "test")) (ELit (LString "--vm-probe")) (ELit (LString "build")) (EFieldAccess (EVar "paths") "bpInput") (EFieldAccess (EVar "paths") "bpOut") (EVar "target"))) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoExpr (EMatch (EApp (EVar "runUnderSeed") (EVar "argv")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "buildErr") (EVar "reason"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "buildOk") (EFieldAccess (EVar "paths") "bpOut"))) (arm (PCon "Ok" (PTuple PWild (PVar "out") (PVar "err"))) () (EApp (EVar "buildErr") (EBinOp "++" (EVar "err") (EVar "out"))))))))))
(DTypeSig true "runProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "runProbe" ((PVar "backend") (PVar "paths") (PVar "extra")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "probeEnv") (EVar "paths"))) (DoExpr (EApp (EVar "runUnderSeed") (EApp (EApp (EApp (EVar "probeRunArgv") (EVar "backend")) (EVar "paths")) (EBinOp "++" (EVar "env") (EVar "extra")))))))
(DTypeSig false "probeEnv" (TyFun (TyCon "BuildPaths") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "probeEnv" ((PVar "paths")) (EListLit (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EFieldAccess (EVar "paths") "bpRoot")) (EBinOp "++" (ELit (LString "MEDAKA=")) (EFieldAccess (EVar "paths") "bpMedaka")) (EBinOp "++" (ELit (LString "MEDAKA_EMITTER=")) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "medaka_emitter")))))))
(DTypeSig false "probeRunArgv" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "probeRunArgv" ((PCon "NativeProbe") (PVar "paths") (PVar "assignments")) (EBinOp "++" (EVar "assignments") (EListLit (EFieldAccess (EVar "paths") "bpOut"))))
(DFunDef false "probeRunArgv" ((PCon "WasmProbe") (PVar "paths") (PVar "assignments")) (EBinOp "++" (EVar "assignments") (EListLit (ELit (LString "node")) (EApp (EVar "wasmHostScript") (EFieldAccess (EVar "paths") "bpRoot")) (EFieldAccess (EVar "paths") "bpOut"))))
(DFunDef false "probeRunArgv" ((PCon "VmProbe") (PVar "paths") (PVar "assignments")) (EBinOp "++" (EVar "assignments") (EListLit (EFieldAccess (EVar "paths") "bpMedaka") (ELit (LString "test")) (ELit (LString "--vm-probe")) (ELit (LString "run")) (EFieldAccess (EVar "paths") "bpOut"))))
(DTypeSig true "probeBuiltHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "probeBuiltHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "probeBuiltHow" ((PCon "WasmProbe")) (ELit (LString "for wasmgc/node")))
(DFunDef false "probeBuiltHow" ((PCon "VmProbe")) (ELit (LString "for the VM")))
(DTypeSig true "probeBuildFailure" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildReport") (TyCon "String"))))))
(DFunDef false "probeBuildFailure" ((PVar "backend") (PVar "paths") (PVar "target") (PVar "rep")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not build ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "probeBuiltHow") (EVar "backend")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (EFieldAccess (EVar "paths") "bpInput")) (EVar "target")) (EApp (EVar "ppBuildReport") (EVar "rep"))))) (ELit (LString ""))))
(DTypeSig true "probeBackendReady" (TyFun (TyCon "ProbeBackend") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "probeBackendReady" ((PCon "NativeProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "VmProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "WasmProbe")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "script") (EApp (EVar "wasmHostScript") (EApp (EVar "probeRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "wasmReadiness") (ERecordCreate "WasmPieces" ((fa "wpEmitter" (EIf (EBinOp "==" (EVar "emitter") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "emitter")))) (fa "wpEmitterFound" (EApp (EVar "fileExists") (EVar "emitter"))) (fa "wpWasmTools" (EApp (EVar "toolReachable") (ELit (LString "wasm-tools")))) (fa "wpNode" (EApp (EVar "toolReachable") (ELit (LString "node")))) (fa "wpScript" (EVar "script")) (fa "wpScriptFound" (EApp (EVar "fileExists") (EVar "script")))))))))
(DData Private "WasmPieces" () ((variant "WasmPieces" (ConNamed (field "wpEmitter" (TyApp (TyCon "Option") (TyCon "String"))) (field "wpEmitterFound" (TyCon "Bool")) (field "wpWasmTools" (TyCon "Bool")) (field "wpNode" (TyCon "Bool")) (field "wpScript" (TyCon "String")) (field "wpScriptFound" (TyCon "Bool"))))) ())
(DTypeSig false "wasmReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmReadiness" ((PVar "pieces")) (EMatch (EFieldAccess (EVar "pieces") "wpEmitter") (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "wasmEmitterUnset") (ELit (LString "--engines wasm"))))) (arm (PCon "Some" (PVar "emitter")) () (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpEmitterFound")) (EApp (EVar "Err") (EApp (EVar "wasmEmitterMissing") (EVar "emitter"))) (EApp (EVar "wasmToolsReadiness") (EVar "pieces"))))))
(DTypeSig false "wasmToolsReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmToolsReadiness" ((PVar "pieces")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpWasmTools")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs wasm-tools on PATH; ")) (EApp (EVar "$core.display") (EVar "wasmToolsRemedy"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpNode")) (EApp (EVar "Err") (ELit (LString "--engines wasm runs each probe under node, which is not on PATH; install Node 24 or later"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpScriptFound")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs the wasm host script ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pieces") "wpScript"))) (ELit (LString "; set MEDAKA_ROOT to a medaka checkout")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "wasmHostScript" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmHostScript" ((PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/wasm/run.js"))))
(DTypeSig false "probeRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "probeRoot" (PWild) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))
