# META
source_lines=128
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
  defaultMedakaRoot,
  runBuildNativeRoots,
  runBuildWasmRoots,
}
import tools.probe_transcript.{runUnderSeed}
import tools.doctest.{Engine(..)}
import support.path.{joinPath}
import support.util.{envOr}

public export data ProbeBackend = NativeProbe | WasmProbe deriving (Eq, Debug)

-- The backend a compiled engine builds its probes with; the interpreter builds
-- none.
export
probeBackendOf : Engine -> Option ProbeBackend
probeBackendOf EngInterp = None
probeBackendOf EngNative = Some NativeProbe
probeBackendOf EngWasm = Some WasmProbe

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

-- Run the built probe [out] with the environment [assignments] and the run's
-- seed.
export
runProbe : ProbeBackend ->
  List String ->
  String ->
  <IO> Result String (Int, String, String)
runProbe backend assignments out =
  runUnderSeed (probeRunArgv backend (probeRoot ()) assignments out)

-- The `env` argument list after the seed assignment: the assignments, then the
-- command.  [root] is the medaka checkout the wasm host script is read from.
export
probeRunArgv : ProbeBackend -> String -> List String -> String -> List String
probeRunArgv NativeProbe _ assignments out = assignments ++ [out]
probeRunArgv WasmProbe root assignments out =
  assignments ++ ["node", wasmHostScript root, out]

-- How a build failure names the backend: "could not build <file> <this>".
export
probeBuiltHow : ProbeBackend -> String
probeBuiltHow NativeProbe = "natively"
probeBuiltHow WasmProbe = "for wasmgc/node"

-- Every tool the backend needs, checked before any build.  The native backend's
-- tools are reported by the build itself, as they always were.
export
probeBackendReady : ProbeBackend -> <IO> Result String Unit
probeBackendReady NativeProbe = Ok ()
probeBackendReady WasmProbe =
  let emitter = envOr "MEDAKA_WASM_EMITTER" ""
  let script = wasmHostScript (probeRoot ())
  wasmReadiness WasmPieces {
    wpEmitter = emitter,
    wpEmitterFound = emitter /= "" && fileExists emitter,
    wpWasmTools = toolAnswers "wasm-tools",
    wpNode = toolAnswers "node",
    wpScript = script,
    wpScriptFound = fileExists script,
  }

-- What the wasm backend found on this machine.
data WasmPieces = WasmPieces {
  wpEmitter : String,
  wpEmitterFound : Bool,
  wpWasmTools : Bool,
  wpNode : Bool,
  wpScript : String,
  wpScriptFound : Bool,
}

-- The first missing piece, as the sentence that says how to supply it.
wasmReadiness : WasmPieces -> Result String Unit
wasmReadiness pieces
  | pieces.wpEmitter == "" =
    Err
      "--engines wasm needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to its path"
  | not pieces.wpEmitterFound =
    Err
      "MEDAKA_WASM_EMITTER points to a missing binary: \{pieces.wpEmitter}; build it with `sh test/wasm/build_wasm_oracle.sh`"
  | not pieces.wpWasmTools =
    Err
      "--engines wasm needs wasm-tools on PATH; install it with `cargo install wasm-tools`"
  | not pieces.wpNode =
    Err "--engines wasm runs each probe under node, which is not on PATH"
  | not pieces.wpScriptFound =
    Err
      "--engines wasm needs the wasm host script \{pieces.wpScript}; set MEDAKA_ROOT to a medaka checkout"
  | otherwise = Ok ()

wasmHostScript : String -> String
wasmHostScript root = joinPath root "test/wasm/run.js"

probeRoot : Unit -> <IO> String
probeRoot _ = envOr "MEDAKA_ROOT" (defaultMedakaRoot ())

-- fail-open-by-design: any non-clean version check reports the tool absent.
toolAnswers : String -> <IO> Bool
toolAnswers tool = match runCommand tool ["--version"]
  Ok (0, _, _) => True
  _ => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "BuildPaths" false) (mem "BuildOptions" false) (mem "BuildReport" false) (mem "defaultMedakaRoot" false) (mem "runBuildNativeRoots" false) (mem "runBuildWasmRoots" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "runUnderSeed" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DData Public "ProbeBackend" () ((variant "NativeProbe" (ConPos)) (variant "WasmProbe" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProbeBackend")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NativeProbe") (PCon "NativeProbe")) () (EVar "True")) (arm (PTuple (PCon "WasmProbe") (PCon "WasmProbe")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProbeBackend")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeProbe") () (ELit (LString "NativeProbe"))) (arm (PCon "WasmProbe") () (ELit (LString "WasmProbe")))))))
(DTypeSig true "probeBackendOf" (TyFun (TyCon "Engine") (TyApp (TyCon "Option") (TyCon "ProbeBackend"))))
(DFunDef false "probeBackendOf" ((PCon "EngInterp")) (EVar "None"))
(DFunDef false "probeBackendOf" ((PCon "EngNative")) (EApp (EVar "Some") (EVar "NativeProbe")))
(DFunDef false "probeBackendOf" ((PCon "EngWasm")) (EApp (EVar "Some") (EVar "WasmProbe")))
(DTypeSig true "buildProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "buildProbe" ((PCon "NativeProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildNativeRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DFunDef false "buildProbe" ((PCon "WasmProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildWasmRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DTypeSig true "runProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "runProbe" ((PVar "backend") (PVar "assignments") (PVar "out")) (EApp (EVar "runUnderSeed") (EApp (EApp (EApp (EApp (EVar "probeRunArgv") (EVar "backend")) (EApp (EVar "probeRoot") (ELit LUnit))) (EVar "assignments")) (EVar "out"))))
(DTypeSig true "probeRunArgv" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "probeRunArgv" ((PCon "NativeProbe") PWild (PVar "assignments") (PVar "out")) (EBinOp "++" (EVar "assignments") (EListLit (EVar "out"))))
(DFunDef false "probeRunArgv" ((PCon "WasmProbe") (PVar "root") (PVar "assignments") (PVar "out")) (EBinOp "++" (EVar "assignments") (EListLit (ELit (LString "node")) (EApp (EVar "wasmHostScript") (EVar "root")) (EVar "out"))))
(DTypeSig true "probeBuiltHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "probeBuiltHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "probeBuiltHow" ((PCon "WasmProbe")) (ELit (LString "for wasmgc/node")))
(DTypeSig true "probeBackendReady" (TyFun (TyCon "ProbeBackend") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "probeBackendReady" ((PCon "NativeProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "WasmProbe")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "script") (EApp (EVar "wasmHostScript") (EApp (EVar "probeRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "wasmReadiness") (ERecordCreate "WasmPieces" ((fa "wpEmitter" (EVar "emitter")) (fa "wpEmitterFound" (EBinOp "&&" (EBinOp "/=" (EVar "emitter") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "emitter")))) (fa "wpWasmTools" (EApp (EVar "toolAnswers") (ELit (LString "wasm-tools")))) (fa "wpNode" (EApp (EVar "toolAnswers") (ELit (LString "node")))) (fa "wpScript" (EVar "script")) (fa "wpScriptFound" (EApp (EVar "fileExists") (EVar "script")))))))))
(DData Private "WasmPieces" () ((variant "WasmPieces" (ConNamed (field "wpEmitter" (TyCon "String")) (field "wpEmitterFound" (TyCon "Bool")) (field "wpWasmTools" (TyCon "Bool")) (field "wpNode" (TyCon "Bool")) (field "wpScript" (TyCon "String")) (field "wpScriptFound" (TyCon "Bool"))))) ())
(DTypeSig false "wasmReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmReadiness" ((PVar "pieces")) (EIf (EBinOp "==" (EFieldAccess (EVar "pieces") "wpEmitter") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "--engines wasm needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to its path"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpEmitterFound")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_WASM_EMITTER points to a missing binary: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pieces") "wpEmitter"))) (ELit (LString "; build it with `sh test/wasm/build_wasm_oracle.sh`")))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpWasmTools")) (EApp (EVar "Err") (ELit (LString "--engines wasm needs wasm-tools on PATH; install it with `cargo install wasm-tools`"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpNode")) (EApp (EVar "Err") (ELit (LString "--engines wasm runs each probe under node, which is not on PATH"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpScriptFound")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs the wasm host script ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pieces") "wpScript"))) (ELit (LString "; set MEDAKA_ROOT to a medaka checkout")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "wasmHostScript" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmHostScript" ((PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/wasm/run.js"))))
(DTypeSig false "probeRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "probeRoot" (PWild) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))
(DTypeSig false "toolAnswers" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "toolAnswers" ((PVar "tool")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "tool")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "BuildPaths" false) (mem "BuildOptions" false) (mem "BuildReport" false) (mem "defaultMedakaRoot" false) (mem "runBuildNativeRoots" false) (mem "runBuildWasmRoots" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "runUnderSeed" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DData Public "ProbeBackend" () ((variant "NativeProbe" (ConPos)) (variant "WasmProbe" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProbeBackend")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NativeProbe") (PCon "NativeProbe")) () (EVar "True")) (arm (PTuple (PCon "WasmProbe") (PCon "WasmProbe")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProbeBackend")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeProbe") () (ELit (LString "NativeProbe"))) (arm (PCon "WasmProbe") () (ELit (LString "WasmProbe")))))))
(DTypeSig true "probeBackendOf" (TyFun (TyCon "Engine") (TyApp (TyCon "Option") (TyCon "ProbeBackend"))))
(DFunDef false "probeBackendOf" ((PCon "EngInterp")) (EVar "None"))
(DFunDef false "probeBackendOf" ((PCon "EngNative")) (EApp (EVar "Some") (EVar "NativeProbe")))
(DFunDef false "probeBackendOf" ((PCon "EngWasm")) (EApp (EVar "Some") (EVar "WasmProbe")))
(DTypeSig true "buildProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "buildProbe" ((PCon "NativeProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildNativeRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DFunDef false "buildProbe" ((PCon "WasmProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildWasmRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DTypeSig true "runProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "runProbe" ((PVar "backend") (PVar "assignments") (PVar "out")) (EApp (EVar "runUnderSeed") (EApp (EApp (EApp (EApp (EVar "probeRunArgv") (EVar "backend")) (EApp (EVar "probeRoot") (ELit LUnit))) (EVar "assignments")) (EVar "out"))))
(DTypeSig true "probeRunArgv" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "probeRunArgv" ((PCon "NativeProbe") PWild (PVar "assignments") (PVar "out")) (EBinOp "++" (EVar "assignments") (EListLit (EVar "out"))))
(DFunDef false "probeRunArgv" ((PCon "WasmProbe") (PVar "root") (PVar "assignments") (PVar "out")) (EBinOp "++" (EVar "assignments") (EListLit (ELit (LString "node")) (EApp (EVar "wasmHostScript") (EVar "root")) (EVar "out"))))
(DTypeSig true "probeBuiltHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "probeBuiltHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "probeBuiltHow" ((PCon "WasmProbe")) (ELit (LString "for wasmgc/node")))
(DTypeSig true "probeBackendReady" (TyFun (TyCon "ProbeBackend") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "probeBackendReady" ((PCon "NativeProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "WasmProbe")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "script") (EApp (EVar "wasmHostScript") (EApp (EVar "probeRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "wasmReadiness") (ERecordCreate "WasmPieces" ((fa "wpEmitter" (EVar "emitter")) (fa "wpEmitterFound" (EBinOp "&&" (EBinOp "/=" (EVar "emitter") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "emitter")))) (fa "wpWasmTools" (EApp (EVar "toolAnswers") (ELit (LString "wasm-tools")))) (fa "wpNode" (EApp (EVar "toolAnswers") (ELit (LString "node")))) (fa "wpScript" (EVar "script")) (fa "wpScriptFound" (EApp (EVar "fileExists") (EVar "script")))))))))
(DData Private "WasmPieces" () ((variant "WasmPieces" (ConNamed (field "wpEmitter" (TyCon "String")) (field "wpEmitterFound" (TyCon "Bool")) (field "wpWasmTools" (TyCon "Bool")) (field "wpNode" (TyCon "Bool")) (field "wpScript" (TyCon "String")) (field "wpScriptFound" (TyCon "Bool"))))) ())
(DTypeSig false "wasmReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmReadiness" ((PVar "pieces")) (EIf (EBinOp "==" (EFieldAccess (EVar "pieces") "wpEmitter") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "--engines wasm needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to its path"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpEmitterFound")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_WASM_EMITTER points to a missing binary: ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pieces") "wpEmitter"))) (ELit (LString "; build it with `sh test/wasm/build_wasm_oracle.sh`")))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpWasmTools")) (EApp (EVar "Err") (ELit (LString "--engines wasm needs wasm-tools on PATH; install it with `cargo install wasm-tools`"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpNode")) (EApp (EVar "Err") (ELit (LString "--engines wasm runs each probe under node, which is not on PATH"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpScriptFound")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs the wasm host script ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pieces") "wpScript"))) (ELit (LString "; set MEDAKA_ROOT to a medaka checkout")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "wasmHostScript" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmHostScript" ((PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/wasm/run.js"))))
(DTypeSig false "probeRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "probeRoot" (PWild) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "defaultMedakaRoot") (ELit LUnit))))
(DTypeSig false "toolAnswers" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "toolAnswers" ((PVar "tool")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "tool")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
