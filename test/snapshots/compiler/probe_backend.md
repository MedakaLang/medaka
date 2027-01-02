# META
source_lines=381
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

import driver.build_cmd.{runBuildNativeRoots}
import driver.build_report.{BuildReport, buildErr, buildOk, ppBuildReport}
import driver.clang_flags.{buildCc}
import driver.install_root.{installedRoot}
import driver.build_request.{BuildPaths(..), BuildOptions(..)}
import driver.wasm_build.{
  runBuildWasmRoots, toolReachable, wasmEmitterMissing, wasmEmitterUnset,
  wasmToolsRemedy
}
import tools.probe_transcript.{
  Splice, builtToken, probeBuildWords, regionLine, runUnderSeed, runningMedaka,
  spliceLine
}
import tools.probe_watch.{WatchFrom(..), runWatched}
import tools.doctest.{Engine(..), engineName}
import types.target_profile.{lookupProfile}
import support.path.{dirOf, joinPath}
import support.util.{envOr, joinNl, joinWith, lookupAssoc, splitNl}
import list.{findMap}
import string.{
  drop,
  fromChars,
  indexOf,
  startsWith,
  stripPrefix,
  take,
  toChars,
}
import char.{isDigit}
import int as Int
import list.{span}

public export data ProbeBackend =
  | NativeProbe
  | WasmProbe
  | VmProbe
  deriving (Eq, Debug)

-- What a probe is built from: the test file at [path], whose text is [source], for
-- [backend].
public export data ProbeSubject = ProbeSubject {
  backend : ProbeBackend,
  path : String,
  source : String,
}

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

-- The `BuildPaths` of a compiled engine's probe build: root, `medaka` and `cc`
-- come from the environment, the entry and output vary per caller.
export
probeBuildPaths : String -> String -> <IO> BuildPaths
probeBuildPaths input out =
  let root = installedRoot ()
  BuildPaths {
    bpRoot = root,
    bpMedaka = envOr "MEDAKA" (runningMedaka root),
    bpCc = buildCc (),
    bpInput = input,
    bpOut = out,
  }

-- Build the probe entry `paths.bpInput` to `paths.bpOut` in the scratch dir
-- [tmpDir].
export
buildProbe : ProbeBackend ->
  BuildPaths ->
  String ->
  BuildOptions ->
  <IO> Result BuildReport BuildReport
buildProbe NativeProbe paths tmpDir options =
  runBuildNativeRoots paths tmpDir (heldTo "llvm/native-posix" options)
buildProbe WasmProbe paths tmpDir options =
  runBuildWasmRoots paths tmpDir options
buildProbe VmProbe paths _ options = match options.boRealTarget
  None => buildErr "VM test probe has no source target"
  Some target =>
    let argv =
      probeEnv paths
        ++ [paths.bpMedaka, "test", "--vm-probe"]
        ++ probeBuildWords ()
        ++ [paths.bpInput, paths.bpOut, target]
        ++ options.boExtraRoots
    match runUnderSeed argv
      Err reason => buildErr reason
      Ok (0, out, _) => match findMap builtToken (splitNl out)
        Some token =>
          builtTokens := (paths.bpOut, token) :: !builtTokens
          buildOk paths.bpOut
        None => buildErr "the VM test probe build named no object"
      Ok (_, out, err) => buildErr (err ++ out)

-- The object each VM probe build of this process wrote, by the path it was
-- written to, newest first: the token its build printed (`saveVmProbe`).  It
-- is kept here and nowhere on disk, since a held test may write the
-- directory the object lies in.
builtTokens : Ref (List (String, String))
builtTokens = Ref []

-- The options of a probe that runs on the host of the profile [name], whatever
-- profile the package selects: the emitter child refuses what `medaka build
-- --target <name>` refuses.  A wasm probe is not held to its host's row: a library
-- writes labels `wasmgc/node` does not grant, `stdlib/benchmark.mdk` every one there
-- is, and its tests run there all the same.  Its emitter refuses what the program it
-- lowers calls and the host lacks (`entry_support.refuseUnservedProbe`).
heldTo : String -> BuildOptions -> BuildOptions
heldTo name options =
  { options | boHostProfile = toOption (lookupProfile name) }

-- Run the probe built to `paths.bpOut` with the run's seed and under its limit, with
-- the environment the probe's own spawns read (`probeEnv`) and the [extra] assignments after it.
-- [arguments] are for the probe program itself: the `args` its `main` reads.
export
runProbeWith : ProbeBackend ->
  BuildPaths ->
  List String ->
  List String ->
  <IO> Result String (Int, String, String)
runProbeWith backend paths extra arguments =
  let env = probeEnv paths
  andThen (probeRunToken backend paths) (token =>
    runWatched
      FromStart
      (probeRunArgv backend paths token (env ++ extra) arguments))

-- What a run is told of the object it is to load: for the VM, the token of
-- the build this process made at that path, and nothing for a backend whose
-- probe a held run cannot be.
probeRunToken : ProbeBackend -> BuildPaths -> Result String String
probeRunToken VmProbe paths = match lookupAssoc paths.bpOut !builtTokens
  Some token => Ok token
  None => Err "no VM test probe was built at \{paths.bpOut} in this run"
probeRunToken _ _ = Ok ""

-- The probe's own spawns (`test_process.medakaBin`) read `MEDAKA`,
-- `MEDAKA_ROOT` and `MEDAKA_EMITTER` from its environment; an unset emitter is
-- the one beside `MEDAKA`, and with none there it stays unset, since that
-- `medaka` is its own emitter.
probeEnv : BuildPaths -> <IO> List String
probeEnv paths =
  let beside = joinPath (dirOf paths.bpMedaka) "medaka_emitter"
  let emitter = if fileExists beside then beside else ""
  [
    "MEDAKA_ROOT=\{paths.bpRoot}",
    "MEDAKA=\{paths.bpMedaka}",
    "MEDAKA_EMITTER=\{envOr "MEDAKA_EMITTER" emitter}",
  ]

-- The `env` argument list after the seed assignment: the assignments, then the
-- command, which hands [arguments] to the probe program.  The wasm host reads
-- a program's arguments from `MDK_ARGS`, split at spaces, which no argument
-- here holds.
probeRunArgv : ProbeBackend ->
  BuildPaths ->
  String ->
  List String ->
  List String ->
  List String
probeRunArgv NativeProbe paths _ assignments arguments =
  assignments ++ [paths.bpOut] ++ arguments
probeRunArgv WasmProbe paths _ assignments arguments =
  assignments
    ++ ["MDK_ARGS=\{joinWith " " arguments}"]
    ++ ["node", wasmHostScript paths.bpRoot, paths.bpOut]
probeRunArgv VmProbe paths token assignments arguments =
  assignments
    ++ [paths.bpMedaka, "test", "--vm-probe", "run", paths.bpOut, token]
    ++ arguments

-- How a build failure names the backend: "could not build <file> <this>".
export
probeBuiltHow : ProbeBackend -> String
probeBuiltHow NativeProbe = "natively"
probeBuiltHow WasmProbe = "for wasmgc/node"
probeBuiltHow VmProbe = "for the VM"

-- Whether the backend's probe is linked with the target's `[foreign-libraries]`:
-- only the native link takes them, as `build` does, so the other backends'
-- scratch manifests carry none and a library absent from disk is no fault of a
-- test that cannot call it.
export
probeLinksLibraries : ProbeBackend -> Bool
probeLinksLibraries NativeProbe = True
probeLinksLibraries WasmProbe = False
probeLinksLibraries VmProbe = False

-- The sentence a probe build failure opens a test runner's error with: the
-- report of building `paths.bpInput` for [backend], which names [target], the
-- file the user gave.  The probe is a copy in a scratch directory that is gone
-- when the run ends, so every spelling of its path in the report is rewritten
-- by [probeNamed]; [splice] says where the probe holds the target's source.
export
probeBuildFailure : ProbeBackend ->
  BuildPaths ->
  Splice ->
  String ->
  BuildReport ->
  String
probeBuildFailure backend paths splice target rep =
  "could not build \{target} \{probeBuiltHow backend}\n\{probeNamed paths.bpInput splice target (ppBuildReport rep)}"

-- [text], from a tool run on the probe at [probePath], with each spelling of
-- that path rewritten to [target], the file the user gave.  A `:LINE:COL` after
-- the path on a line of the probe's copy of the target ([splice]) is that
-- position in the target: `<target>:LINE:COL`.  Any other position is one in
-- the generated code around the copy, so it is kept apart from the name:
-- `<target> (in the generated probe, LINE:COL)`.  A path with no position
-- becomes `<target>`.  The source line a diagnostic echoes under a position of
-- the copy is numbered as the target's line, and one echoed under any other
-- position, a line the user did not write, is left out (`echoedOf`).
export
probeNamed : String -> Splice -> String -> String -> String
probeNamed probePath splice target text
  | probePath == "" = text
  | otherwise = go (echoedOf probePath splice text)
  where
    go s = match indexOf probePath s
      None => s
      Some at =>
        let (named, after) =
          probePosition splice target (drop (at + stringLength probePath) s)
        take at s ++ named ++ go after

-- [target] with the position a leading `:LINE:COL` of [s] names, and the text
-- after it; `(target, s)` when [s] does not begin with one.
probePosition : Splice -> String -> String -> (String, String)
probePosition splice target s = match stripPrefix ":" s
  None => (target, s)
  Some fromLine =>
    let (line, afterLine) = digitRun fromLine
    match stripPrefix ":" afterLine
      None => (target, s)
      Some fromCol =>
        let (col, after) = digitRun fromCol
        if line == "" || col == "" then
          (target, s)
        else
          let probeLine = Int.parse line
          match andThen probeLine (spliceLine splice)
            Some n => ("\{target}:\{intToString n}:\{col}", after)
            None => match andThen probeLine (regionLine splice)
              Some (n, kind) => (
                "\{target}:\{intToString n} (in the \{kind} there, reprinted at \{line}:\{col} of the generated probe)",
                after,
              )
              None =>
                ("\{target} (in the generated probe, \{line}:\{col})", after)

-- [text] with the source a diagnostic echoes under a position of the probe as
-- the target has it.  The renderer (`ppDiagCliLines`) writes three lines under a
-- header: a gutter, `N | <source>`, and a gutter with the caret.  Under a
-- position of the probe's copy of the target the number becomes the target's;
-- under any other the three are dropped, since the line is generated.
echoedOf : String -> Splice -> String -> String
echoedOf probePath splice text = joinNl (go (splitNl text))
  where
    go (header :: gutter :: source :: caret :: rest)
      | startsWith "  |" gutter
        && startsWith
          "  |"
          caret = match echoedLine probePath splice header source
        NotEchoed => header :: go (gutter :: source :: caret :: rest)
        EchoedAs line => header :: gutter :: line :: caret :: go rest
        EchoedGenerated => header :: go rest
    go (line :: rest) = line :: go rest
    go [] = []

-- What the line under a header is: no echo of the position it names, an echo of
-- a line of the target, numbered as the target's, or one of generated code.
data Echo = NotEchoed | EchoedAs String | EchoedGenerated

echoedLine : String -> Splice -> String -> String -> Echo
echoedLine probePath splice header line =
  let (digits, rest) = digitRun line
  let echoed =
    startsWith " | " rest && isSome (indexOf "\{probePath}:\{digits}:" header)
  if not echoed then
    NotEchoed
  else match andThen (Int.parse digits) (spliceLine splice)
    Some n => EchoedAs "\{intToString n}\{rest}"
    None => EchoedGenerated

-- The line of the first `<probePath>:LINE:` in [text]: where in the generated
-- probe a tool's message stands.  `None` when [text] names the probe at no
-- position.
export
probeLineIn : String -> String -> Option Int
probeLineIn probePath text = do
  at <- indexOf probePath text
  fromLine <- stripPrefix ":" (drop (at + stringLength probePath) text)
  let (line, afterLine) = digitRun fromLine
  if startsWith ":" afterLine then Int.parse line else None

digitRun : String -> (String, String)
digitRun s =
  let (digits, rest) = span isDigit (toList (toChars s))
  (fromChars digits, fromChars rest)

-- Every tool the backend needs, checked before any build.  The native build
-- reports its own missing tools.
export
probeBackendReady : ProbeBackend -> <IO> Result String Unit
probeBackendReady NativeProbe = Ok ()
probeBackendReady VmProbe = Ok ()
probeBackendReady WasmProbe =
  let emitter = envOr "MEDAKA_WASM_EMITTER" ""
  let script = wasmHostScript (installedRoot ())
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "runBuildNativeRoots" false))))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" false) (mem "buildErr" false) (mem "buildOk" false) (mem "ppBuildReport" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildPaths" true) (mem "BuildOptions" true))))
(DUse false (UseGroup ("driver" "wasm_build") ((mem "runBuildWasmRoots" false) (mem "toolReachable" false) (mem "wasmEmitterMissing" false) (mem "wasmEmitterUnset" false) (mem "wasmToolsRemedy" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Splice" false) (mem "builtToken" false) (mem "probeBuildWords" false) (mem "regionLine" false) (mem "runUnderSeed" false) (mem "runningMedaka" false) (mem "spliceLine" false))))
(DUse false (UseGroup ("tools" "probe_watch") ((mem "WatchFrom" true) (mem "runWatched" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true) (mem "engineName" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "lookupProfile" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinNl" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "splitNl" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("string") ((mem "drop" false) (mem "fromChars" false) (mem "indexOf" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "take" false) (mem "toChars" false))))
(DUse false (UseGroup ("char") ((mem "isDigit" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "span" false))))
(DData Public "ProbeBackend" () ((variant "NativeProbe" (ConPos)) (variant "WasmProbe" (ConPos)) (variant "VmProbe" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProbeBackend")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NativeProbe") (PCon "NativeProbe")) () (EVar "True")) (arm (PTuple (PCon "WasmProbe") (PCon "WasmProbe")) () (EVar "True")) (arm (PTuple (PCon "VmProbe") (PCon "VmProbe")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProbeBackend")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeProbe") () (ELit (LString "NativeProbe"))) (arm (PCon "WasmProbe") () (ELit (LString "WasmProbe"))) (arm (PCon "VmProbe") () (ELit (LString "VmProbe")))))))
(DData Public "ProbeSubject" () ((variant "ProbeSubject" (ConNamed (field "backend" (TyCon "ProbeBackend")) (field "path" (TyCon "String")) (field "source" (TyCon "String"))))) ())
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
(DTypeSig true "probeBuildPaths" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildPaths")))))
(DFunDef false "probeBuildPaths" ((PVar "input") (PVar "out")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EApp (EVar "runningMedaka") (EVar "root")))) (fa "bpCc" (EApp (EVar "buildCc") (ELit LUnit))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out")))))))
(DTypeSig true "buildProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "buildProbe" ((PCon "NativeProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildNativeRoots") (EVar "paths")) (EVar "tmpDir")) (EApp (EApp (EVar "heldTo") (ELit (LString "llvm/native-posix"))) (EVar "options"))))
(DFunDef false "buildProbe" ((PCon "WasmProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildWasmRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DFunDef false "buildProbe" ((PCon "VmProbe") (PVar "paths") PWild (PVar "options")) (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "None") () (EApp (EVar "buildErr") (ELit (LString "VM test probe has no source target")))) (arm (PCon "Some" (PVar "target")) () (EBlock (DoLet false false (PVar "argv") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "probeEnv") (EVar "paths")) (EListLit (EFieldAccess (EVar "paths") "bpMedaka") (ELit (LString "test")) (ELit (LString "--vm-probe")))) (EApp (EVar "probeBuildWords") (ELit LUnit))) (EListLit (EFieldAccess (EVar "paths") "bpInput") (EFieldAccess (EVar "paths") "bpOut") (EVar "target"))) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoExpr (EMatch (EApp (EVar "runUnderSeed") (EVar "argv")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "buildErr") (EVar "reason"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EMatch (EApp (EApp (EVar "findMap") (EVar "builtToken")) (EApp (EVar "splitNl") (EVar "out"))) (arm (PCon "Some" (PVar "token")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "builtTokens")) (EBinOp "::" (ETuple (EFieldAccess (EVar "paths") "bpOut") (EVar "token")) (EUnOp "!" (EVar "builtTokens"))))) (DoExpr (EApp (EVar "buildOk") (EFieldAccess (EVar "paths") "bpOut"))))) (arm (PCon "None") () (EApp (EVar "buildErr") (ELit (LString "the VM test probe build named no object")))))) (arm (PCon "Ok" (PTuple PWild (PVar "out") (PVar "err"))) () (EApp (EVar "buildErr") (EBinOp "++" (EVar "err") (EVar "out"))))))))))
(DTypeSig false "builtTokens" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "builtTokens" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "heldTo" (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyCon "BuildOptions"))))
(DFunDef false "heldTo" ((PVar "name") (PVar "options")) (ERecordUpdate (EVar "options") ((fa "boHostProfile" (EApp (EVar "toOption") (EApp (EVar "lookupProfile") (EVar "name")))))))
(DTypeSig true "runProbeWith" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))))
(DFunDef false "runProbeWith" ((PVar "backend") (PVar "paths") (PVar "extra") (PVar "arguments")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "probeEnv") (EVar "paths"))) (DoExpr (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "probeRunToken") (EVar "backend")) (EVar "paths"))) (ELam ((PVar "token")) (EApp (EApp (EVar "runWatched") (EVar "FromStart")) (EApp (EApp (EApp (EApp (EApp (EVar "probeRunArgv") (EVar "backend")) (EVar "paths")) (EVar "token")) (EBinOp "++" (EVar "env") (EVar "extra"))) (EVar "arguments"))))))))
(DTypeSig false "probeRunToken" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "probeRunToken" ((PCon "VmProbe") (PVar "paths")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "paths") "bpOut")) (EUnOp "!" (EVar "builtTokens"))) (arm (PCon "Some" (PVar "token")) () (EApp (EVar "Ok") (EVar "token"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no VM test probe was built at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpOut"))) (ELit (LString " in this run")))))))
(DFunDef false "probeRunToken" (PWild PWild) (EApp (EVar "Ok") (ELit (LString ""))))
(DTypeSig false "probeEnv" (TyFun (TyCon "BuildPaths") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "probeEnv" ((PVar "paths")) (EBlock (DoLet false false (PVar "beside") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EFieldAccess (EVar "paths") "bpMedaka"))) (ELit (LString "medaka_emitter")))) (DoLet false false (PVar "emitter") (EIf (EApp (EVar "fileExists") (EVar "beside")) (EVar "beside") (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpRoot"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpMedaka"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMITTER=")) (EApp (EVar "$core.display") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EVar "emitter")))) (ELit (LString "")))))))
(DTypeSig false "probeRunArgv" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "probeRunArgv" ((PCon "NativeProbe") (PVar "paths") PWild (PVar "assignments") (PVar "arguments")) (EBinOp "++" (EBinOp "++" (EVar "assignments") (EListLit (EFieldAccess (EVar "paths") "bpOut"))) (EVar "arguments")))
(DFunDef false "probeRunArgv" ((PCon "WasmProbe") (PVar "paths") PWild (PVar "assignments") (PVar "arguments")) (EBinOp "++" (EBinOp "++" (EVar "assignments") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MDK_ARGS=")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "arguments")))) (ELit (LString ""))))) (EListLit (ELit (LString "node")) (EApp (EVar "wasmHostScript") (EFieldAccess (EVar "paths") "bpRoot")) (EFieldAccess (EVar "paths") "bpOut"))))
(DFunDef false "probeRunArgv" ((PCon "VmProbe") (PVar "paths") (PVar "token") (PVar "assignments") (PVar "arguments")) (EBinOp "++" (EBinOp "++" (EVar "assignments") (EListLit (EFieldAccess (EVar "paths") "bpMedaka") (ELit (LString "test")) (ELit (LString "--vm-probe")) (ELit (LString "run")) (EFieldAccess (EVar "paths") "bpOut") (EVar "token"))) (EVar "arguments")))
(DTypeSig true "probeBuiltHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "probeBuiltHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "probeBuiltHow" ((PCon "WasmProbe")) (ELit (LString "for wasmgc/node")))
(DFunDef false "probeBuiltHow" ((PCon "VmProbe")) (ELit (LString "for the VM")))
(DTypeSig true "probeLinksLibraries" (TyFun (TyCon "ProbeBackend") (TyCon "Bool")))
(DFunDef false "probeLinksLibraries" ((PCon "NativeProbe")) (EVar "True"))
(DFunDef false "probeLinksLibraries" ((PCon "WasmProbe")) (EVar "False"))
(DFunDef false "probeLinksLibraries" ((PCon "VmProbe")) (EVar "False"))
(DTypeSig true "probeBuildFailure" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "BuildReport") (TyCon "String")))))))
(DFunDef false "probeBuildFailure" ((PVar "backend") (PVar "paths") (PVar "splice") (PVar "target") (PVar "rep")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not build ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "probeBuiltHow") (EVar "backend")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "probeNamed") (EFieldAccess (EVar "paths") "bpInput")) (EVar "splice")) (EVar "target")) (EApp (EVar "ppBuildReport") (EVar "rep"))))) (ELit (LString ""))))
(DTypeSig true "probeNamed" (TyFun (TyCon "String") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "probeNamed" ((PVar "probePath") (PVar "splice") (PVar "target") (PVar "text")) (ELetGroup ((lgb "go" (clause ((PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "probePath")) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" (PVar "at")) () (EBlock (DoLet false false (PTuple (PVar "named") (PVar "after")) (EApp (EApp (EApp (EVar "probePosition") (EVar "splice")) (EVar "target")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "at") (EApp (EVar "stringLength") (EVar "probePath")))) (EVar "s")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "take") (EVar "at")) (EVar "s")) (EVar "named")) (EApp (EVar "go") (EVar "after")))))))))) (EIf (EBinOp "==" (EVar "probePath") (ELit (LString ""))) (EVar "text") (EIf (EVar "otherwise") (EApp (EVar "go") (EApp (EApp (EApp (EVar "echoedOf") (EVar "probePath")) (EVar "splice")) (EVar "text"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "probePosition" (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "probePosition" ((PVar "splice") (PVar "target") (PVar "s")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EVar "s")) (arm (PCon "None") () (ETuple (EVar "target") (EVar "s"))) (arm (PCon "Some" (PVar "fromLine")) () (EBlock (DoLet false false (PTuple (PVar "line") (PVar "afterLine")) (EApp (EVar "digitRun") (EVar "fromLine"))) (DoExpr (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EVar "afterLine")) (arm (PCon "None") () (ETuple (EVar "target") (EVar "s"))) (arm (PCon "Some" (PVar "fromCol")) () (EBlock (DoLet false false (PTuple (PVar "col") (PVar "after")) (EApp (EVar "digitRun") (EVar "fromCol"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "line") (ELit (LString ""))) (EBinOp "==" (EVar "col") (ELit (LString "")))) (ETuple (EVar "target") (EVar "s")) (EBlock (DoLet false false (PVar "probeLine") (EApp (EVar "Int.parse") (EVar "line"))) (DoExpr (EMatch (EApp (EApp (EVar "andThen") (EVar "probeLine")) (EApp (EVar "spliceLine") (EVar "splice"))) (arm (PCon "Some" (PVar "n")) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))) (EVar "after"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "andThen") (EVar "probeLine")) (EApp (EVar "regionLine") (EVar "splice"))) (arm (PCon "Some" (PTuple (PVar "n") (PVar "kind"))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " (in the "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " there, reprinted at "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString " of the generated probe)"))) (EVar "after"))) (arm (PCon "None") () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " (in the generated probe, "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ")"))) (EVar "after"))))))))))))))))))
(DTypeSig false "echoedOf" (TyFun (TyCon "String") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "echoedOf" ((PVar "probePath") (PVar "splice") (PVar "text")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "header") (PCons (PVar "gutter") (PCons (PVar "source") (PCons (PVar "caret") (PVar "rest")))))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "  |"))) (EVar "gutter")) (EApp (EApp (EVar "startsWith") (ELit (LString "  |"))) (EVar "caret"))) (EMatch (EApp (EApp (EApp (EApp (EVar "echoedLine") (EVar "probePath")) (EVar "splice")) (EVar "header")) (EVar "source")) (arm (PCon "NotEchoed") () (EBinOp "::" (EVar "header") (EApp (EVar "go") (EBinOp "::" (EVar "gutter") (EBinOp "::" (EVar "source") (EBinOp "::" (EVar "caret") (EVar "rest"))))))) (arm (PCon "EchoedAs" (PVar "line")) () (EBinOp "::" (EVar "header") (EBinOp "::" (EVar "gutter") (EBinOp "::" (EVar "line") (EBinOp "::" (EVar "caret") (EApp (EVar "go") (EVar "rest"))))))) (arm (PCon "EchoedGenerated") () (EBinOp "::" (EVar "header") (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "line") (PVar "rest"))) (EBinOp "::" (EVar "line") (EApp (EVar "go") (EVar "rest")))) (clause ((PList)) (EListLit)))) (EApp (EVar "joinNl") (EApp (EVar "go") (EApp (EVar "splitNl") (EVar "text"))))))
(DData Private "Echo" () ((variant "NotEchoed" (ConPos)) (variant "EchoedAs" (ConPos (TyCon "String"))) (variant "EchoedGenerated" (ConPos))) ())
(DTypeSig false "echoedLine" (TyFun (TyCon "String") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Echo"))))))
(DFunDef false "echoedLine" ((PVar "probePath") (PVar "splice") (PVar "header") (PVar "line")) (EBlock (DoLet false false (PTuple (PVar "digits") (PVar "rest")) (EApp (EVar "digitRun") (EVar "line"))) (DoLet false false (PVar "echoed") (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString " | "))) (EVar "rest")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "probePath"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "digits"))) (ELit (LString ":")))) (EVar "header"))))) (DoExpr (EIf (EApp (EVar "not") (EVar "echoed")) (EVar "NotEchoed") (EMatch (EApp (EApp (EVar "andThen") (EApp (EVar "Int.parse") (EVar "digits"))) (EApp (EVar "spliceLine") (EVar "splice"))) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "EchoedAs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (arm (PCon "None") () (EVar "EchoedGenerated")))))))
(DTypeSig true "probeLineIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "probeLineIn" ((PVar "probePath") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (EVar "probePath")) (EVar "text"))) (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "at") (EApp (EVar "stringLength") (EVar "probePath")))) (EVar "text")))) (ELam ((PVar "fromLine")) (ELet false (PTuple (PVar "line") (PVar "afterLine")) (EApp (EVar "digitRun") (EVar "fromLine")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":"))) (EVar "afterLine")) (EApp (EVar "Int.parse") (EVar "line")) (EVar "None"))))))))
(DTypeSig false "digitRun" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "digitRun" ((PVar "s")) (EBlock (DoLet false false (PTuple (PVar "digits") (PVar "rest")) (EApp (EApp (EVar "span") (EVar "isDigit")) (EApp (EVar "toList") (EApp (EVar "toChars") (EVar "s"))))) (DoExpr (ETuple (EApp (EVar "fromChars") (EVar "digits")) (EApp (EVar "fromChars") (EVar "rest"))))))
(DTypeSig true "probeBackendReady" (TyFun (TyCon "ProbeBackend") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "probeBackendReady" ((PCon "NativeProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "VmProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "WasmProbe")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "script") (EApp (EVar "wasmHostScript") (EApp (EVar "installedRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "wasmReadiness") (ERecordCreate "WasmPieces" ((fa "wpEmitter" (EIf (EBinOp "==" (EVar "emitter") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "emitter")))) (fa "wpEmitterFound" (EApp (EVar "fileExists") (EVar "emitter"))) (fa "wpWasmTools" (EApp (EVar "toolReachable") (ELit (LString "wasm-tools")))) (fa "wpNode" (EApp (EVar "toolReachable") (ELit (LString "node")))) (fa "wpScript" (EVar "script")) (fa "wpScriptFound" (EApp (EVar "fileExists") (EVar "script")))))))))
(DData Private "WasmPieces" () ((variant "WasmPieces" (ConNamed (field "wpEmitter" (TyApp (TyCon "Option") (TyCon "String"))) (field "wpEmitterFound" (TyCon "Bool")) (field "wpWasmTools" (TyCon "Bool")) (field "wpNode" (TyCon "Bool")) (field "wpScript" (TyCon "String")) (field "wpScriptFound" (TyCon "Bool"))))) ())
(DTypeSig false "wasmReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmReadiness" ((PVar "pieces")) (EMatch (EFieldAccess (EVar "pieces") "wpEmitter") (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "wasmEmitterUnset") (ELit (LString "--engines wasm"))))) (arm (PCon "Some" (PVar "emitter")) () (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpEmitterFound")) (EApp (EVar "Err") (EApp (EVar "wasmEmitterMissing") (EVar "emitter"))) (EApp (EVar "wasmToolsReadiness") (EVar "pieces"))))))
(DTypeSig false "wasmToolsReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmToolsReadiness" ((PVar "pieces")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpWasmTools")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs wasm-tools on PATH; ")) (EApp (EVar "$core.display") (EVar "wasmToolsRemedy"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpNode")) (EApp (EVar "Err") (ELit (LString "--engines wasm runs each probe under node, which is not on PATH; install Node 24 or later"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpScriptFound")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs the wasm host script ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pieces") "wpScript"))) (ELit (LString "; set MEDAKA_ROOT to a medaka checkout")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "wasmHostScript" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmHostScript" ((PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/wasm/run.js"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "runBuildNativeRoots" false))))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" false) (mem "buildErr" false) (mem "buildOk" false) (mem "ppBuildReport" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildPaths" true) (mem "BuildOptions" true))))
(DUse false (UseGroup ("driver" "wasm_build") ((mem "runBuildWasmRoots" false) (mem "toolReachable" false) (mem "wasmEmitterMissing" false) (mem "wasmEmitterUnset" false) (mem "wasmToolsRemedy" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Splice" false) (mem "builtToken" false) (mem "probeBuildWords" false) (mem "regionLine" false) (mem "runUnderSeed" false) (mem "runningMedaka" false) (mem "spliceLine" false))))
(DUse false (UseGroup ("tools" "probe_watch") ((mem "WatchFrom" true) (mem "runWatched" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true) (mem "engineName" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "lookupProfile" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinNl" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "splitNl" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("string") ((mem "drop" false) (mem "fromChars" false) (mem "indexOf" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "take" false) (mem "toChars" false))))
(DUse false (UseGroup ("char") ((mem "isDigit" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "span" false))))
(DData Public "ProbeBackend" () ((variant "NativeProbe" (ConPos)) (variant "WasmProbe" (ConPos)) (variant "VmProbe" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProbeBackend")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NativeProbe") (PCon "NativeProbe")) () (EVar "True")) (arm (PTuple (PCon "WasmProbe") (PCon "WasmProbe")) () (EVar "True")) (arm (PTuple (PCon "VmProbe") (PCon "VmProbe")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProbeBackend")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NativeProbe") () (ELit (LString "NativeProbe"))) (arm (PCon "WasmProbe") () (ELit (LString "WasmProbe"))) (arm (PCon "VmProbe") () (ELit (LString "VmProbe")))))))
(DData Public "ProbeSubject" () ((variant "ProbeSubject" (ConNamed (field "backend" (TyCon "ProbeBackend")) (field "path" (TyCon "String")) (field "source" (TyCon "String"))))) ())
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
(DTypeSig true "probeBuildPaths" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildPaths")))))
(DFunDef false "probeBuildPaths" ((PVar "input") (PVar "out")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EApp (EVar "runningMedaka") (EVar "root")))) (fa "bpCc" (EApp (EVar "buildCc") (ELit LUnit))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out")))))))
(DTypeSig true "buildProbe" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "buildProbe" ((PCon "NativeProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildNativeRoots") (EVar "paths")) (EVar "tmpDir")) (EApp (EApp (EVar "heldTo") (ELit (LString "llvm/native-posix"))) (EVar "options"))))
(DFunDef false "buildProbe" ((PCon "WasmProbe") (PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EApp (EApp (EVar "runBuildWasmRoots") (EVar "paths")) (EVar "tmpDir")) (EVar "options")))
(DFunDef false "buildProbe" ((PCon "VmProbe") (PVar "paths") PWild (PVar "options")) (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "None") () (EApp (EVar "buildErr") (ELit (LString "VM test probe has no source target")))) (arm (PCon "Some" (PVar "target")) () (EBlock (DoLet false false (PVar "argv") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "probeEnv") (EVar "paths")) (EListLit (EFieldAccess (EVar "paths") "bpMedaka") (ELit (LString "test")) (ELit (LString "--vm-probe")))) (EApp (EVar "probeBuildWords") (ELit LUnit))) (EListLit (EFieldAccess (EVar "paths") "bpInput") (EFieldAccess (EVar "paths") "bpOut") (EVar "target"))) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoExpr (EMatch (EApp (EVar "runUnderSeed") (EVar "argv")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "buildErr") (EVar "reason"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EMatch (EApp (EApp (EVar "findMap") (EVar "builtToken")) (EApp (EVar "splitNl") (EVar "out"))) (arm (PCon "Some" (PVar "token")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "builtTokens")) (EBinOp "::" (ETuple (EFieldAccess (EVar "paths") "bpOut") (EVar "token")) (EUnOp "!" (EVar "builtTokens"))))) (DoExpr (EApp (EVar "buildOk") (EFieldAccess (EVar "paths") "bpOut"))))) (arm (PCon "None") () (EApp (EVar "buildErr") (ELit (LString "the VM test probe build named no object")))))) (arm (PCon "Ok" (PTuple PWild (PVar "out") (PVar "err"))) () (EApp (EVar "buildErr") (EBinOp "++" (EVar "err") (EVar "out"))))))))))
(DTypeSig false "builtTokens" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "builtTokens" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig false "heldTo" (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyCon "BuildOptions"))))
(DFunDef false "heldTo" ((PVar "name") (PVar "options")) (ERecordUpdate (EVar "options") ((fa "boHostProfile" (EApp (EVar "toOption") (EApp (EVar "lookupProfile") (EVar "name")))))))
(DTypeSig true "runProbeWith" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))))
(DFunDef false "runProbeWith" ((PVar "backend") (PVar "paths") (PVar "extra") (PVar "arguments")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "probeEnv") (EVar "paths"))) (DoExpr (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "probeRunToken") (EVar "backend")) (EVar "paths"))) (ELam ((PVar "token")) (EApp (EApp (EVar "runWatched") (EVar "FromStart")) (EApp (EApp (EApp (EApp (EApp (EVar "probeRunArgv") (EVar "backend")) (EVar "paths")) (EVar "token")) (EBinOp "++" (EVar "env") (EVar "extra"))) (EVar "arguments"))))))))
(DTypeSig false "probeRunToken" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "probeRunToken" ((PCon "VmProbe") (PVar "paths")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "paths") "bpOut")) (EUnOp "!" (EVar "builtTokens"))) (arm (PCon "Some" (PVar "token")) () (EApp (EVar "Ok") (EVar "token"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no VM test probe was built at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpOut"))) (ELit (LString " in this run")))))))
(DFunDef false "probeRunToken" (PWild PWild) (EApp (EVar "Ok") (ELit (LString ""))))
(DTypeSig false "probeEnv" (TyFun (TyCon "BuildPaths") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "probeEnv" ((PVar "paths")) (EBlock (DoLet false false (PVar "beside") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EFieldAccess (EVar "paths") "bpMedaka"))) (ELit (LString "medaka_emitter")))) (DoLet false false (PVar "emitter") (EIf (EApp (EVar "fileExists") (EVar "beside")) (EVar "beside") (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpRoot"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA=")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpMedaka"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMITTER=")) (EApp (EVar "$core.display") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EVar "emitter")))) (ELit (LString "")))))))
(DTypeSig false "probeRunArgv" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "probeRunArgv" ((PCon "NativeProbe") (PVar "paths") PWild (PVar "assignments") (PVar "arguments")) (EBinOp "++" (EBinOp "++" (EVar "assignments") (EListLit (EFieldAccess (EVar "paths") "bpOut"))) (EVar "arguments")))
(DFunDef false "probeRunArgv" ((PCon "WasmProbe") (PVar "paths") PWild (PVar "assignments") (PVar "arguments")) (EBinOp "++" (EBinOp "++" (EVar "assignments") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MDK_ARGS=")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "arguments")))) (ELit (LString ""))))) (EListLit (ELit (LString "node")) (EApp (EVar "wasmHostScript") (EFieldAccess (EVar "paths") "bpRoot")) (EFieldAccess (EVar "paths") "bpOut"))))
(DFunDef false "probeRunArgv" ((PCon "VmProbe") (PVar "paths") (PVar "token") (PVar "assignments") (PVar "arguments")) (EBinOp "++" (EBinOp "++" (EVar "assignments") (EListLit (EFieldAccess (EVar "paths") "bpMedaka") (ELit (LString "test")) (ELit (LString "--vm-probe")) (ELit (LString "run")) (EFieldAccess (EVar "paths") "bpOut") (EVar "token"))) (EVar "arguments")))
(DTypeSig true "probeBuiltHow" (TyFun (TyCon "ProbeBackend") (TyCon "String")))
(DFunDef false "probeBuiltHow" ((PCon "NativeProbe")) (ELit (LString "natively")))
(DFunDef false "probeBuiltHow" ((PCon "WasmProbe")) (ELit (LString "for wasmgc/node")))
(DFunDef false "probeBuiltHow" ((PCon "VmProbe")) (ELit (LString "for the VM")))
(DTypeSig true "probeLinksLibraries" (TyFun (TyCon "ProbeBackend") (TyCon "Bool")))
(DFunDef false "probeLinksLibraries" ((PCon "NativeProbe")) (EVar "True"))
(DFunDef false "probeLinksLibraries" ((PCon "WasmProbe")) (EVar "False"))
(DFunDef false "probeLinksLibraries" ((PCon "VmProbe")) (EVar "False"))
(DTypeSig true "probeBuildFailure" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "BuildReport") (TyCon "String")))))))
(DFunDef false "probeBuildFailure" ((PVar "backend") (PVar "paths") (PVar "splice") (PVar "target") (PVar "rep")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not build ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "probeBuiltHow") (EVar "backend")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "probeNamed") (EFieldAccess (EVar "paths") "bpInput")) (EVar "splice")) (EVar "target")) (EApp (EVar "ppBuildReport") (EVar "rep"))))) (ELit (LString ""))))
(DTypeSig true "probeNamed" (TyFun (TyCon "String") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "probeNamed" ((PVar "probePath") (PVar "splice") (PVar "target") (PVar "text")) (ELetGroup ((lgb "go" (clause ((PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "probePath")) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" (PVar "at")) () (EBlock (DoLet false false (PTuple (PVar "named") (PVar "after")) (EApp (EApp (EApp (EVar "probePosition") (EVar "splice")) (EVar "target")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "at") (EApp (EVar "stringLength") (EVar "probePath")))) (EVar "s")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "take") (EVar "at")) (EVar "s")) (EVar "named")) (EApp (EVar "go") (EVar "after")))))))))) (EIf (EBinOp "==" (EVar "probePath") (ELit (LString ""))) (EVar "text") (EIf (EVar "otherwise") (EApp (EVar "go") (EApp (EApp (EApp (EVar "echoedOf") (EVar "probePath")) (EVar "splice")) (EVar "text"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "probePosition" (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "probePosition" ((PVar "splice") (PVar "target") (PVar "s")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EVar "s")) (arm (PCon "None") () (ETuple (EVar "target") (EVar "s"))) (arm (PCon "Some" (PVar "fromLine")) () (EBlock (DoLet false false (PTuple (PVar "line") (PVar "afterLine")) (EApp (EVar "digitRun") (EVar "fromLine"))) (DoExpr (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EVar "afterLine")) (arm (PCon "None") () (ETuple (EVar "target") (EVar "s"))) (arm (PCon "Some" (PVar "fromCol")) () (EBlock (DoLet false false (PTuple (PVar "col") (PVar "after")) (EApp (EVar "digitRun") (EVar "fromCol"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "line") (ELit (LString ""))) (EBinOp "==" (EVar "col") (ELit (LString "")))) (ETuple (EVar "target") (EVar "s")) (EBlock (DoLet false false (PVar "probeLine") (EApp (EVar "Int.parse") (EVar "line"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "andThen") (EVar "probeLine")) (EApp (EVar "spliceLine") (EVar "splice"))) (arm (PCon "Some" (PVar "n")) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))) (EVar "after"))) (arm (PCon "None") () (EMatch (EApp (EApp (EMethodRef "andThen") (EVar "probeLine")) (EApp (EVar "regionLine") (EVar "splice"))) (arm (PCon "Some" (PTuple (PVar "n") (PVar "kind"))) () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " (in the "))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString " there, reprinted at "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString " of the generated probe)"))) (EVar "after"))) (arm (PCon "None") () (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " (in the generated probe, "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ")"))) (EVar "after"))))))))))))))))))
(DTypeSig false "echoedOf" (TyFun (TyCon "String") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "echoedOf" ((PVar "probePath") (PVar "splice") (PVar "text")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "header") (PCons (PVar "gutter") (PCons (PVar "source") (PCons (PVar "caret") (PVar "rest")))))) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "  |"))) (EVar "gutter")) (EApp (EApp (EVar "startsWith") (ELit (LString "  |"))) (EVar "caret"))) (EMatch (EApp (EApp (EApp (EApp (EVar "echoedLine") (EVar "probePath")) (EVar "splice")) (EVar "header")) (EVar "source")) (arm (PCon "NotEchoed") () (EBinOp "::" (EVar "header") (EApp (EVar "go") (EBinOp "::" (EVar "gutter") (EBinOp "::" (EVar "source") (EBinOp "::" (EVar "caret") (EVar "rest"))))))) (arm (PCon "EchoedAs" (PVar "line")) () (EBinOp "::" (EVar "header") (EBinOp "::" (EVar "gutter") (EBinOp "::" (EVar "line") (EBinOp "::" (EVar "caret") (EApp (EVar "go") (EVar "rest"))))))) (arm (PCon "EchoedGenerated") () (EBinOp "::" (EVar "header") (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PVar "line") (PVar "rest"))) (EBinOp "::" (EVar "line") (EApp (EVar "go") (EVar "rest")))) (clause ((PList)) (EListLit)))) (EApp (EVar "joinNl") (EApp (EVar "go") (EApp (EVar "splitNl") (EVar "text"))))))
(DData Private "Echo" () ((variant "NotEchoed" (ConPos)) (variant "EchoedAs" (ConPos (TyCon "String"))) (variant "EchoedGenerated" (ConPos))) ())
(DTypeSig false "echoedLine" (TyFun (TyCon "String") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Echo"))))))
(DFunDef false "echoedLine" ((PVar "probePath") (PVar "splice") (PVar "header") (PVar "line")) (EBlock (DoLet false false (PTuple (PVar "digits") (PVar "rest")) (EApp (EVar "digitRun") (EVar "line"))) (DoLet false false (PVar "echoed") (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString " | "))) (EVar "rest")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "probePath"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "digits"))) (ELit (LString ":")))) (EVar "header"))))) (DoExpr (EIf (EApp (EVar "not") (EVar "echoed")) (EVar "NotEchoed") (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EVar "Int.parse") (EVar "digits"))) (EApp (EVar "spliceLine") (EVar "splice"))) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "EchoedAs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (arm (PCon "None") () (EVar "EchoedGenerated")))))))
(DTypeSig true "probeLineIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "probeLineIn" ((PVar "probePath") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (EVar "probePath")) (EVar "text"))) (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "at") (EApp (EVar "stringLength") (EVar "probePath")))) (EVar "text")))) (ELam ((PVar "fromLine")) (ELet false (PTuple (PVar "line") (PVar "afterLine")) (EApp (EVar "digitRun") (EVar "fromLine")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString ":"))) (EVar "afterLine")) (EApp (EVar "Int.parse") (EVar "line")) (EVar "None"))))))))
(DTypeSig false "digitRun" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "digitRun" ((PVar "s")) (EBlock (DoLet false false (PTuple (PVar "digits") (PVar "rest")) (EApp (EApp (EVar "span") (EVar "isDigit")) (EApp (EMethodRef "toList") (EApp (EVar "toChars") (EVar "s"))))) (DoExpr (ETuple (EApp (EVar "fromChars") (EVar "digits")) (EApp (EVar "fromChars") (EVar "rest"))))))
(DTypeSig true "probeBackendReady" (TyFun (TyCon "ProbeBackend") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "probeBackendReady" ((PCon "NativeProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "VmProbe")) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "probeBackendReady" ((PCon "WasmProbe")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "script") (EApp (EVar "wasmHostScript") (EApp (EVar "installedRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "wasmReadiness") (ERecordCreate "WasmPieces" ((fa "wpEmitter" (EIf (EBinOp "==" (EVar "emitter") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EVar "emitter")))) (fa "wpEmitterFound" (EApp (EVar "fileExists") (EVar "emitter"))) (fa "wpWasmTools" (EApp (EVar "toolReachable") (ELit (LString "wasm-tools")))) (fa "wpNode" (EApp (EVar "toolReachable") (ELit (LString "node")))) (fa "wpScript" (EVar "script")) (fa "wpScriptFound" (EApp (EVar "fileExists") (EVar "script")))))))))
(DData Private "WasmPieces" () ((variant "WasmPieces" (ConNamed (field "wpEmitter" (TyApp (TyCon "Option") (TyCon "String"))) (field "wpEmitterFound" (TyCon "Bool")) (field "wpWasmTools" (TyCon "Bool")) (field "wpNode" (TyCon "Bool")) (field "wpScript" (TyCon "String")) (field "wpScriptFound" (TyCon "Bool"))))) ())
(DTypeSig false "wasmReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmReadiness" ((PVar "pieces")) (EMatch (EFieldAccess (EVar "pieces") "wpEmitter") (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "wasmEmitterUnset") (ELit (LString "--engines wasm"))))) (arm (PCon "Some" (PVar "emitter")) () (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpEmitterFound")) (EApp (EVar "Err") (EApp (EVar "wasmEmitterMissing") (EVar "emitter"))) (EApp (EVar "wasmToolsReadiness") (EVar "pieces"))))))
(DTypeSig false "wasmToolsReadiness" (TyFun (TyCon "WasmPieces") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wasmToolsReadiness" ((PVar "pieces")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpWasmTools")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs wasm-tools on PATH; ")) (EApp (EVar "$core.display") (EVar "wasmToolsRemedy"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpNode")) (EApp (EVar "Err") (ELit (LString "--engines wasm runs each probe under node, which is not on PATH; install Node 24 or later"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "pieces") "wpScriptFound")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--engines wasm needs the wasm host script ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "pieces") "wpScript"))) (ELit (LString "; set MEDAKA_ROOT to a medaka checkout")))) (EIf (EVar "otherwise") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "wasmHostScript" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmHostScript" ((PVar "root")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "test/wasm/run.js"))))
