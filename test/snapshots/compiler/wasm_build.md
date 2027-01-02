# META
source_lines=300
stages=DESUGAR,MARK
# SOURCE
-- `medaka build --target wasm`: the emitter's WAT, assembled, validated and stripped, and
-- the loaders an edge build writes beside it.

import driver.build_report.{
  BuildReport(..), buildErr, withBuildNotes, withEnvelopeOk, refusedWith
}
import driver.scratch_dir.{withBuildScratch}
import driver.build_request.{
  BuildTarget(..), BuildPaths(..), BuildRun(..), BuildOptions(..),
  defaultBuildOptions
}
import driver.build_output.{finishedAt, couldNotWrite, firstWriteError}
import driver.kept_ir.{effectiveKeepIr, keepIrOutcome, keptIrPath}
import driver.link_inputs.{EntryPlace(..), judgedFirst}
import driver.emitter_call.{
  askedEnvelope, stripTrailingUnit, underNoProfile, dropTrailingNewline,
  forwardEmitterStderr, runEmitterFor
}
import support.path.{hostTextAt, dirOf, baseOf, chopExt, joinPath}
import support.util.{envOr}
import list.{findMap, zip}
import string.{endsWith, startsWith}
import support.stage_count.{forwardStageLines}
import io.{runCommandOk}
import driver.search_roots.{targetEntryRoots}
import driver.package_graph.{entryDirOf}
import types.target_profile.{TargetProfile, selectedProfile, profileName}
import backend.wasm_loader.{edgeLoader, edgeBytesLoader, isEdgeLoader}
import driver.front_gate.{GateAsk}
import driver.emit_child.{emitDiagExitCode}

-- The wasm target's steps are the native one's, with the WasmGC emitter for the LLVM one and
-- `wasm-tools parse` and `validate` for clang.
--
-- The emitter is a compiled program named by MEDAKA_WASM_EMITTER
-- (`test/wasm/build_wasm_oracle.sh` makes one, test/bin/wasm_emit_modules_main), and an unset
-- variable is an error that names it: no build puts that program beside `medaka`, and `medaka
-- run` of the entry stands in for it no better, since `medaka` is then whatever the PATH has.
export
runBuildWasm : BuildPaths ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildWasm paths options frontGate = withBuildScratch
  (tmpDir => runBuildWasmIn BuildRun {
    brPaths = paths,
    brTmpDir = tmpDir,
    brOptions = options,
    brGate = frontGate,
  })

-- The build verb's root set and options, as `runBuildNativeIn` gives the native
-- verb: no extra roots and no sibling target.
runBuildWasmIn : BuildRun -> <IO> Result BuildReport BuildReport
runBuildWasmIn run = runBuildWasmRootsGo { run |
  brOptions = { defaultBuildOptions |
    boKeepIr = run.brOptions.boKeepIr,
    boQuietEmit = run.brOptions.boQuietEmit,
  },
}

-- The wasm twin of `runBuildNativeRoots`, for `medaka test`'s wasm engine: its
-- synthesized entry sits in a scratch dir, so `boExtraRoots` carries the real
-- project's roots, and `boRealTarget` the file the entry stands for.  Like the
-- native entry it runs under no target profile.
export
runBuildWasmRoots : BuildPaths ->
  String ->
  BuildOptions ->
  <IO> Result BuildReport BuildReport
runBuildWasmRoots paths tmpDir options = underNoProfile
  (_ => runBuildWasmRootsGo BuildRun {
    brPaths = paths,
    brTmpDir = tmpDir,
    brOptions = options,
    brGate = None,
  })

-- The front-end gate runs in the wasm emitter child, so an unset or missing
-- `MEDAKA_WASM_EMITTER`, or a missing `wasm-tools`, is reported before any
-- diagnostic about the program: without the emitter there is no gate.
runBuildWasmRootsGo : BuildRun -> <IO> Result BuildReport BuildReport
runBuildWasmRootsGo run =
  let paths = run.brPaths
  let tmpDir = run.brTmpDir
  let options = run.brOptions
  let frontGate = run.brGate
  let root = paths.bpRoot
  let inputAbs = paths.bpInput
  let outPath = paths.bpOut
  let runtimeP = joinPath root "stdlib/runtime.mdk"
  let preludeP = joinPath root "stdlib/core.mdk"
  let compilerDir = joinPath root "compiler"
  let stdlibDir = joinPath root "stdlib"
  let inputRoots = targetEntryRoots stdlibDir inputAbs ++ options.boExtraRoots
  let watPath = joinPath tmpDir "program.wat"
  let diagPath = joinPath tmpDir "diag.json"
  let emitArgsBase =
    [runtimeP, preludeP, inputAbs] ++ inputRoots ++ [compilerDir, stdlibDir]
  let wasmEmitter = envOr "MEDAKA_WASM_EMITTER" ""
  let edgeOutErr = edgeOutPathError outPath
  let place = EntryPlace {
    epStdlibDir = stdlibDir,
    epInput = inputAbs,
    epHome = entryDirOf stdlibDir inputAbs,
  }
  let early = match judgedFirst frontGate place
    Err status => Some status
    Ok _ => edgeOutErr
  match early
    Some status => buildErr status
    None =>
      if wasmEmitter == "" then
        buildErr ("error: " ++ wasmEmitterUnset "--target wasm")
      else if not (fileExists wasmEmitter) then
        buildErr ("error: " ++ wasmEmitterMissing wasmEmitter)
      else match probeWasmTools ()
        None =>
          buildErr "error: wasm-tools not found on PATH; \{wasmToolsRemedy}"
        Some _ => match runEmitterFor run diagPath wasmEmitter emitArgsBase
          Err e =>
            buildErr
              "error: could not run the wasm emitter `\{wasmEmitter}`: \{e}\{otherEmitterNote wasmEmitter}"
          Ok (code, watRaw, emitRaw) =>
            let emitErr = forwardStageLines emitRaw
            let envelope = askedEnvelope frontGate diagPath
            if code == emitDiagExitCode then
              refusedWith envelope (dropTrailingNewline emitErr)
            else if code /= 0 then
              buildErr
                "error: wasm emitter failed compiling \{inputAbs}\n\{emitErr}\{otherEmitterNote wasmEmitter}"
            else
              forwardEmitterStderr options.boQuietEmit emitErr
              let wat = stripTrailingUnit watRaw
              if stringLength wat == 0 then
                buildErr
                  "error: wasm emitter produced empty WAT for \{inputAbs}\n\{emitErr}\{otherEmitterNote wasmEmitter}"
              else match writeFile watPath wat
                Err e => buildErr (couldNotWrite "WAT" e)
                Ok _ =>
                  -- Copied after the assembly, as the native build copies its IR after the link.
                  let res =
                    flatMap
                      (r => match writeEdgeLoader root outPath
                        Some e => buildErr e
                        None => Ok r)
                      (wasmAssemble watPath outPath inputAbs)
                  let (keptIr, keepNotes) =
                    if effectiveKeepIr options.boKeepIr then
                      keepIrOutcome (keptIrPath TWasm outPath) wat
                    else
                      (None, [])
                  withEnvelopeOk
                    envelope
                    (withBuildNotes keptIr "" keepNotes res)

-- Whether `wasm-tools` can be run.
probeWasmTools : Unit -> <IO> Option Unit
probeWasmTools _ = if toolReachable "wasm-tools" then Some () else None

-- Whether `<tool> --version` exits 0.
-- fail-open-by-design: any non-clean version check reports the tool absent, the
-- same as a spawn failure.
export
toolReachable : String -> <IO> Bool
toolReachable tool = match runCommand tool ["--version"]
  Ok (0, _, _) => True
  _ => False

-- The sentences a missing wasm emitter or `wasm-tools` earns.  `medaka build`
-- and `medaka test --engines wasm` name the verb differently and share the
-- rest, so each caller supplies its own stem.
export
wasmEmitterUnset : String -> String
wasmEmitterUnset verb =
  "\{verb} needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to the path of test/bin/\{wasmEmitterProgram}"

-- The one program of that script's that takes the arguments a build gives.
wasmEmitterProgram : String
wasmEmitterProgram = "wasm_emit_modules_main"

-- What a failed run adds when MEDAKA_WASM_EMITTER names a program of another
-- name: one that reads its arguments differently fails on the program it is
-- given, and its message names no emitter.
export
otherEmitterNote : String -> String
otherEmitterNote path =
  if baseOf path == wasmEmitterProgram then
    ""
  else
    "\nnote: MEDAKA_WASM_EMITTER names `\{path}`; a build needs `\{wasmEmitterProgram}`, which `sh test/wasm/build_wasm_oracle.sh` writes to test/bin/"

export
wasmEmitterMissing : String -> String
wasmEmitterMissing path =
  "MEDAKA_WASM_EMITTER points to a missing binary: \{path}; build it with `sh test/wasm/build_wasm_oracle.sh`"

export
wasmToolsRemedy : String
wasmToolsRemedy = "install it with `cargo install wasm-tools`"

-- Assembles the WAT with `wasm-tools parse`, validates the module, and strips its debug names,
-- which are a third of its bytes.  Validation comes first so that its errors have the names.
wasmAssemble : String -> String -> String -> <IO> Result BuildReport BuildReport
wasmAssemble watPath outPath inputAbs = finishedAt
  (dirOf watPath)
  outPath
  (made => do
    _ <- mapErr
      (e => "error: assembling \{inputAbs} failed\n\{e}")
      (runCommandOk "wasm-tools" ["parse", watPath, "-o", made])
    _ <- mapErr
      (e => "error: validating \{outPath} failed\n\{e}")
      (runCommandOk "wasm-tools" ["validate", "--features=all", made])
    _ <- mapErr
      (e => "error: stripping \{outPath} failed\n\{e}")
      (runCommandOk "wasm-tools" ["strip", "--all", made, "-o", made])
    Ok "built \{inputAbs} -> \{outPath}")

-- An edge build's `-o` is judged before anything is emitted: the loader files are
-- named from it, so a name that is not `.wasm`, or whose loaders would overwrite
-- the host module copy (`medaka_host.mjs`) or the other loader form (`<x>.bytes.mjs`),
-- must leave nothing behind.  So must one where a file no build wrote has a loader's
-- name.  `None` is also what every other profile gets.
edgeOutPathError : String -> <IO> Option String
edgeOutPathError outPath = do
  p <- !selectedProfile
  if isNone (edgeLoader p "") then
    None
  else
    orElseWith (edgeOutNameError p outPath) (_ =>
      findMap (edgeTaken p) (edgeFiles outPath))

-- The files an edge build writes beside [outPath], each with what tells a file
-- of that name an earlier build wrote.
edgeFiles : String -> List (String, String -> Bool)
edgeFiles outPath =
  let base = chopExt outPath
  [
    (base ++ ".mjs", isEdgeLoader),
    (base ++ ".bytes.mjs", isEdgeLoader),
    (
      joinPath (dirOf outPath) "medaka_host.mjs",
      startsWith "// medaka_host.mjs ",
    ),
  ]

-- The refusal of a build whose loader would take the place of the file [path]
-- that no build wrote.  A link of that name is `linkFault`'s to judge.
edgeTaken : TargetProfile -> (String, String -> Bool) -> <IO> Option String
edgeTaken p (path, written) =
  let own = match readFile path
    Ok text => written text
    Err _ => not (fileExists path)
  if own || isSymlink path == Ok True then
    None
  else
    Some
      "error: --target \{profileName p} writes a loader to `\{path}`, which is a file no build wrote; move it, or choose another `-o` name"

edgeOutNameError : TargetProfile -> String -> Option String
edgeOutNameError p outPath =
  let stem = chopExt (baseOf outPath)
  if not (endsWith ".wasm" outPath) then
    Some
      "error: --target \{profileName p} writes a loader beside the wasm and needs `-o` to end in `.wasm`, got `\{outPath}`"
  else if stem == "medaka_host" || endsWith ".bytes" stem then
    Some
      "error: --target \{profileName p} writes `\{stem}.mjs` and `\{stem}.bytes.mjs` beside the wasm, which would collide with the host module copy or the other loader form; choose a `-o` name other than `medaka_host` or one ending in `.bytes`, got `\{outPath}`"
  else
    None

-- An edge build also writes the loader beside the wasm (compiler/backend/
-- wasm_loader.mdk): `<base>.mjs`, `<base>.bytes.mjs`, and a copy of the host
-- module they import.  `None` is success, and also what every other profile gets.
writeEdgeLoader : String -> String -> <IO> Option String
writeEdgeLoader root outPath = do
  p <- !selectedProfile
  texts <- edgeTexts p (baseOf outPath)
  writeEdgeFiles root outPath p texts

edgeTexts : TargetProfile -> String -> Option (String, String)
edgeTexts p wasmFile = do
  sourceForm <- edgeLoader p wasmFile
  map (b => (sourceForm, b)) (edgeBytesLoader p wasmFile)

writeEdgeFiles : String ->
  String ->
  TargetProfile ->
  (String, String) ->
  <IO> Option String
writeEdgeFiles root outPath _p (sourceForm, bytesForm) =
  let hostSrc = joinPath root "playground/medaka_host.mjs"
  match readFile hostSrc
    Err e =>
      Some
        "error: cannot read the wasm host module at `\{hostSrc}`: \{hostTextAt hostSrc e}; set MEDAKA_ROOT to your medaka checkout"
    Ok host =>
      firstWriteError
        (zip (map fst (edgeFiles outPath)) [sourceForm, bytesForm, host])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false) (mem "withBuildNotes" false) (mem "withEnvelopeOk" false) (mem "refusedWith" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "withBuildScratch" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildTarget" true) (mem "BuildPaths" true) (mem "BuildRun" true) (mem "BuildOptions" true) (mem "defaultBuildOptions" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "finishedAt" false) (mem "couldNotWrite" false) (mem "firstWriteError" false))))
(DUse false (UseGroup ("driver" "kept_ir") ((mem "effectiveKeepIr" false) (mem "keepIrOutcome" false) (mem "keptIrPath" false))))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "EntryPlace" true) (mem "judgedFirst" false))))
(DUse false (UseGroup ("driver" "emitter_call") ((mem "askedEnvelope" false) (mem "stripTrailingUnit" false) (mem "underNoProfile" false) (mem "dropTrailingNewline" false) (mem "forwardEmitterStderr" false) (mem "runEmitterFor" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "baseOf" false) (mem "chopExt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectedProfile" false) (mem "profileName" false))))
(DUse false (UseGroup ("backend" "wasm_loader") ((mem "edgeLoader" false) (mem "edgeBytesLoader" false) (mem "isEdgeLoader" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitDiagExitCode" false))))
(DTypeSig true "runBuildWasm" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasm" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EVar "runBuildWasmIn") (ERecordCreate "BuildRun" ((fa "brPaths" (EVar "paths")) (fa "brTmpDir" (EVar "tmpDir")) (fa "brOptions" (EVar "options")) (fa "brGate" (EVar "frontGate"))))))))
(DTypeSig false "runBuildWasmIn" (TyFun (TyCon "BuildRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "runBuildWasmIn" ((PVar "run")) (EApp (EVar "runBuildWasmRootsGo") (ERecordUpdate (EVar "run") ((fa "brOptions" (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EFieldAccess (EVar "run") "brOptions") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EFieldAccess (EVar "run") "brOptions") "boQuietEmit")))))))))
(DTypeSig true "runBuildWasmRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasmRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EVar "underNoProfile") (ELam (PWild) (EApp (EVar "runBuildWasmRootsGo") (ERecordCreate "BuildRun" ((fa "brPaths" (EVar "paths")) (fa "brTmpDir" (EVar "tmpDir")) (fa "brOptions" (EVar "options")) (fa "brGate" (EVar "None"))))))))
(DTypeSig false "runBuildWasmRootsGo" (TyFun (TyCon "BuildRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "runBuildWasmRootsGo" ((PVar "run")) (EBlock (DoLet false false (PVar "paths") (EFieldAccess (EVar "run") "brPaths")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "run") "brTmpDir")) (DoLet false false (PVar "options") (EFieldAccess (EVar "run") "brOptions")) (DoLet false false (PVar "frontGate") (EFieldAccess (EVar "run") "brGate")) (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "inputAbs")) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "watPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.wat")))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "wasmEmitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "edgeOutErr") (EApp (EVar "edgeOutPathError") (EVar "outPath"))) (DoLet false false (PVar "place") (ERecordCreate "EntryPlace" ((fa "epStdlibDir" (EVar "stdlibDir")) (fa "epInput" (EVar "inputAbs")) (fa "epHome" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "inputAbs")))))) (DoLet false false (PVar "early") (EMatch (EApp (EApp (EVar "judgedFirst") (EVar "frontGate")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "Some") (EVar "status"))) (arm (PCon "Ok" PWild) () (EVar "edgeOutErr")))) (DoExpr (EMatch (EVar "early") (arm (PCon "Some" (PVar "status")) () (EApp (EVar "buildErr") (EVar "status"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "wasmEmitter") (ELit (LString ""))) (EApp (EVar "buildErr") (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "wasmEmitterUnset") (ELit (LString "--target wasm"))))) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "wasmEmitter"))) (EApp (EVar "buildErr") (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "wasmEmitterMissing") (EVar "wasmEmitter")))) (EMatch (EApp (EVar "probeWasmTools") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm-tools not found on PATH; ")) (EApp (EVar "$core.display") (EVar "wasmToolsRemedy"))) (ELit (LString ""))))) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "run")) (EVar "diagPath")) (EVar "wasmEmitter")) (EVar "emitArgsBase")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the wasm emitter `")) (EApp (EVar "$core.display") (EVar "wasmEmitter"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "otherEmitterNote") (EVar "wasmEmitter")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "watRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "otherEmitterNote") (EVar "wasmEmitter")))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "wat") (EApp (EVar "stripTrailingUnit") (EVar "watRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "wat")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter produced empty WAT for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "otherEmitterNote") (EVar "wasmEmitter")))) (ELit (LString "")))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "watPath")) (EVar "wat")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "WAT"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EMatch (EApp (EApp (EVar "writeEdgeLoader") (EVar "root")) (EVar "outPath")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "r")))))) (EApp (EApp (EApp (EVar "wasmAssemble") (EVar "watPath")) (EVar "outPath")) (EVar "inputAbs")))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EApp (EApp (EVar "keptIrPath") (EVar "TWasm")) (EVar "outPath"))) (EVar "wat")) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))))))
(DTypeSig false "probeWasmTools" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeWasmTools" (PWild) (EIf (EApp (EVar "toolReachable") (ELit (LString "wasm-tools"))) (EApp (EVar "Some") (ELit LUnit)) (EVar "None")))
(DTypeSig true "toolReachable" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "toolReachable" ((PVar "tool")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "tool")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "wasmEmitterUnset" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmEmitterUnset" ((PVar "verb")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to the path of test/bin/"))) (EApp (EVar "$core.display") (EVar "wasmEmitterProgram"))) (ELit (LString ""))))
(DTypeSig false "wasmEmitterProgram" (TyCon "String"))
(DFunDef false "wasmEmitterProgram" () (ELit (LString "wasm_emit_modules_main")))
(DTypeSig true "otherEmitterNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "otherEmitterNote" ((PVar "path")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "path")) (EVar "wasmEmitterProgram")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\nnote: MEDAKA_WASM_EMITTER names `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`; a build needs `"))) (EApp (EVar "$core.display") (EVar "wasmEmitterProgram"))) (ELit (LString "`, which `sh test/wasm/build_wasm_oracle.sh` writes to test/bin/")))))
(DTypeSig true "wasmEmitterMissing" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmEmitterMissing" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_WASM_EMITTER points to a missing binary: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "; build it with `sh test/wasm/build_wasm_oracle.sh`"))))
(DTypeSig true "wasmToolsRemedy" (TyCon "String"))
(DFunDef false "wasmToolsRemedy" () (ELit (LString "install it with `cargo install wasm-tools`")))
(DTypeSig false "wasmAssemble" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "wasmAssemble" ((PVar "watPath") (PVar "outPath") (PVar "inputAbs")) (EApp (EApp (EApp (EVar "finishedAt") (EApp (EVar "dirOf") (EVar "watPath"))) (EVar "outPath")) (ELam ((PVar "made")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: assembling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "parse")) (EVar "watPath") (ELit (LString "-o")) (EVar "made"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: validating ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "validate")) (ELit (LString "--features=all")) (EVar "made"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: stripping ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "strip")) (ELit (LString "--all")) (EVar "made") (ELit (LString "-o")) (EVar "made"))))) (ELam (PWild) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))
(DTypeSig false "edgeOutPathError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutPathError" ((PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (ELit (LString "")))) (EVar "None") (EApp (EApp (EVar "orElseWith") (EApp (EApp (EVar "edgeOutNameError") (EVar "p")) (EVar "outPath"))) (ELam (PWild) (EApp (EApp (EVar "findMap") (EApp (EVar "edgeTaken") (EVar "p"))) (EApp (EVar "edgeFiles") (EVar "outPath")))))))))
(DTypeSig false "edgeFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "edgeFiles" ((PVar "outPath")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "chopExt") (EVar "outPath"))) (DoExpr (EListLit (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".mjs"))) (EVar "isEdgeLoader")) (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".bytes.mjs"))) (EVar "isEdgeLoader")) (ETuple (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "outPath"))) (ELit (LString "medaka_host.mjs"))) (EApp (EVar "startsWith") (ELit (LString "// medaka_host.mjs "))))))))
(DTypeSig false "edgeTaken" (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "edgeTaken" ((PVar "p") (PTuple (PVar "path") (PVar "written"))) (EBlock (DoLet false false (PVar "own") (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "written") (EVar "text"))) (arm (PCon "Err" PWild) () (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))))) (DoExpr (EIf (EBinOp "||" (EVar "own") (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True")))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader to `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`, which is a file no build wrote; move it, or choose another `-o` name"))))))))
(DTypeSig false "edgeOutNameError" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutNameError" ((PVar "p") (PVar "outPath")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "outPath")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".wasm"))) (EVar "outPath"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader beside the wasm and needs `-o` to end in `.wasm`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "stem") (ELit (LString "medaka_host"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".bytes"))) (EVar "stem"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mjs` and `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".bytes.mjs` beside the wasm, which would collide with the host module copy or the other loader form; choose a `-o` name other than `medaka_host` or one ending in `.bytes`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EVar "None"))))))
(DTypeSig false "writeEdgeLoader" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writeEdgeLoader" ((PVar "root") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeTexts") (EVar "p")) (EApp (EVar "baseOf") (EVar "outPath")))) (ELam ((PVar "texts")) (EApp (EApp (EApp (EApp (EVar "writeEdgeFiles") (EVar "root")) (EVar "outPath")) (EVar "p")) (EVar "texts")))))))
(DTypeSig false "edgeTexts" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "edgeTexts" ((PVar "p") (PVar "wasmFile")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (EVar "wasmFile"))) (ELam ((PVar "sourceForm")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "sourceForm") (EVar "b")))) (EApp (EApp (EVar "edgeBytesLoader") (EVar "p")) (EVar "wasmFile"))))))
(DTypeSig false "writeEdgeFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "writeEdgeFiles" ((PVar "root") (PVar "outPath") (PVar "_p") (PTuple (PVar "sourceForm") (PVar "bytesForm"))) (EBlock (DoLet false false (PVar "hostSrc") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "playground/medaka_host.mjs")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "hostSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the wasm host module at `")) (EApp (EVar "$core.display") (EVar "hostSrc"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "hostSrc")) (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "host")) () (EApp (EVar "firstWriteError") (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "edgeFiles") (EVar "outPath")))) (EListLit (EVar "sourceForm") (EVar "bytesForm") (EVar "host")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false) (mem "withBuildNotes" false) (mem "withEnvelopeOk" false) (mem "refusedWith" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "withBuildScratch" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildTarget" true) (mem "BuildPaths" true) (mem "BuildRun" true) (mem "BuildOptions" true) (mem "defaultBuildOptions" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "finishedAt" false) (mem "couldNotWrite" false) (mem "firstWriteError" false))))
(DUse false (UseGroup ("driver" "kept_ir") ((mem "effectiveKeepIr" false) (mem "keepIrOutcome" false) (mem "keptIrPath" false))))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "EntryPlace" true) (mem "judgedFirst" false))))
(DUse false (UseGroup ("driver" "emitter_call") ((mem "askedEnvelope" false) (mem "stripTrailingUnit" false) (mem "underNoProfile" false) (mem "dropTrailingNewline" false) (mem "forwardEmitterStderr" false) (mem "runEmitterFor" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "baseOf" false) (mem "chopExt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false) (mem "selectedProfile" false) (mem "profileName" false))))
(DUse false (UseGroup ("backend" "wasm_loader") ((mem "edgeLoader" false) (mem "edgeBytesLoader" false) (mem "isEdgeLoader" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitDiagExitCode" false))))
(DTypeSig true "runBuildWasm" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasm" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EVar "runBuildWasmIn") (ERecordCreate "BuildRun" ((fa "brPaths" (EVar "paths")) (fa "brTmpDir" (EVar "tmpDir")) (fa "brOptions" (EVar "options")) (fa "brGate" (EVar "frontGate"))))))))
(DTypeSig false "runBuildWasmIn" (TyFun (TyCon "BuildRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "runBuildWasmIn" ((PVar "run")) (EApp (EVar "runBuildWasmRootsGo") (ERecordUpdate (EVar "run") ((fa "brOptions" (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EFieldAccess (EVar "run") "brOptions") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EFieldAccess (EVar "run") "brOptions") "boQuietEmit")))))))))
(DTypeSig true "runBuildWasmRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildWasmRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EApp (EVar "underNoProfile") (ELam (PWild) (EApp (EVar "runBuildWasmRootsGo") (ERecordCreate "BuildRun" ((fa "brPaths" (EVar "paths")) (fa "brTmpDir" (EVar "tmpDir")) (fa "brOptions" (EVar "options")) (fa "brGate" (EVar "None"))))))))
(DTypeSig false "runBuildWasmRootsGo" (TyFun (TyCon "BuildRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "runBuildWasmRootsGo" ((PVar "run")) (EBlock (DoLet false false (PVar "paths") (EFieldAccess (EVar "run") "brPaths")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "run") "brTmpDir")) (DoLet false false (PVar "options") (EFieldAccess (EVar "run") "brOptions")) (DoLet false false (PVar "frontGate") (EFieldAccess (EVar "run") "brGate")) (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "inputAbs")) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "watPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.wat")))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "wasmEmitter") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_WASM_EMITTER"))) (ELit (LString "")))) (DoLet false false (PVar "edgeOutErr") (EApp (EVar "edgeOutPathError") (EVar "outPath"))) (DoLet false false (PVar "place") (ERecordCreate "EntryPlace" ((fa "epStdlibDir" (EVar "stdlibDir")) (fa "epInput" (EVar "inputAbs")) (fa "epHome" (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "inputAbs")))))) (DoLet false false (PVar "early") (EMatch (EApp (EApp (EVar "judgedFirst") (EVar "frontGate")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "Some") (EVar "status"))) (arm (PCon "Ok" PWild) () (EVar "edgeOutErr")))) (DoExpr (EMatch (EVar "early") (arm (PCon "Some" (PVar "status")) () (EApp (EVar "buildErr") (EVar "status"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "wasmEmitter") (ELit (LString ""))) (EApp (EVar "buildErr") (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "wasmEmitterUnset") (ELit (LString "--target wasm"))))) (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "wasmEmitter"))) (EApp (EVar "buildErr") (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "wasmEmitterMissing") (EVar "wasmEmitter")))) (EMatch (EApp (EVar "probeWasmTools") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm-tools not found on PATH; ")) (EApp (EVar "$core.display") (EVar "wasmToolsRemedy"))) (ELit (LString ""))))) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "run")) (EVar "diagPath")) (EVar "wasmEmitter")) (EVar "emitArgsBase")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the wasm emitter `")) (EApp (EVar "$core.display") (EVar "wasmEmitter"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "otherEmitterNote") (EVar "wasmEmitter")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "watRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "otherEmitterNote") (EVar "wasmEmitter")))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "wat") (EApp (EVar "stripTrailingUnit") (EVar "watRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "wat")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: wasm emitter produced empty WAT for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "otherEmitterNote") (EVar "wasmEmitter")))) (ELit (LString "")))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "watPath")) (EVar "wat")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "WAT"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EMatch (EApp (EApp (EVar "writeEdgeLoader") (EVar "root")) (EVar "outPath")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "r")))))) (EApp (EApp (EApp (EVar "wasmAssemble") (EVar "watPath")) (EVar "outPath")) (EVar "inputAbs")))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EApp (EApp (EVar "keptIrPath") (EVar "TWasm")) (EVar "outPath"))) (EVar "wat")) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))))))
(DTypeSig false "probeWasmTools" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeWasmTools" (PWild) (EIf (EApp (EVar "toolReachable") (ELit (LString "wasm-tools"))) (EApp (EVar "Some") (ELit LUnit)) (EVar "None")))
(DTypeSig true "toolReachable" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "toolReachable" ((PVar "tool")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "tool")) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "wasmEmitterUnset" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmEmitterUnset" ((PVar "verb")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " needs a wasm emitter; build one with `sh test/wasm/build_wasm_oracle.sh` and set MEDAKA_WASM_EMITTER to the path of test/bin/"))) (EApp (EVar "$core.display") (EVar "wasmEmitterProgram"))) (ELit (LString ""))))
(DTypeSig false "wasmEmitterProgram" (TyCon "String"))
(DFunDef false "wasmEmitterProgram" () (ELit (LString "wasm_emit_modules_main")))
(DTypeSig true "otherEmitterNote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "otherEmitterNote" ((PVar "path")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "path")) (EVar "wasmEmitterProgram")) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\nnote: MEDAKA_WASM_EMITTER names `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`; a build needs `"))) (EApp (EVar "$core.display") (EVar "wasmEmitterProgram"))) (ELit (LString "`, which `sh test/wasm/build_wasm_oracle.sh` writes to test/bin/")))))
(DTypeSig true "wasmEmitterMissing" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "wasmEmitterMissing" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_WASM_EMITTER points to a missing binary: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "; build it with `sh test/wasm/build_wasm_oracle.sh`"))))
(DTypeSig true "wasmToolsRemedy" (TyCon "String"))
(DFunDef false "wasmToolsRemedy" () (ELit (LString "install it with `cargo install wasm-tools`")))
(DTypeSig false "wasmAssemble" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "wasmAssemble" ((PVar "watPath") (PVar "outPath") (PVar "inputAbs")) (EApp (EApp (EApp (EVar "finishedAt") (EApp (EVar "dirOf") (EVar "watPath"))) (EVar "outPath")) (ELam ((PVar "made")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: assembling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "parse")) (EVar "watPath") (ELit (LString "-o")) (EVar "made"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: validating ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "validate")) (ELit (LString "--features=all")) (EVar "made"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: stripping ")) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EApp (EApp (EVar "runCommandOk") (ELit (LString "wasm-tools"))) (EListLit (ELit (LString "strip")) (ELit (LString "--all")) (EVar "made") (ELit (LString "-o")) (EVar "made"))))) (ELam (PWild) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))
(DTypeSig false "edgeOutPathError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutPathError" ((PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (ELit (LString "")))) (EVar "None") (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EVar "edgeOutNameError") (EVar "p")) (EVar "outPath"))) (ELam (PWild) (EApp (EApp (EVar "findMap") (EApp (EVar "edgeTaken") (EVar "p"))) (EApp (EVar "edgeFiles") (EVar "outPath")))))))))
(DTypeSig false "edgeFiles" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "edgeFiles" ((PVar "outPath")) (EBlock (DoLet false false (PVar "base") (EApp (EVar "chopExt") (EVar "outPath"))) (DoExpr (EListLit (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".mjs"))) (EVar "isEdgeLoader")) (ETuple (EBinOp "++" (EVar "base") (ELit (LString ".bytes.mjs"))) (EVar "isEdgeLoader")) (ETuple (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "outPath"))) (ELit (LString "medaka_host.mjs"))) (EApp (EVar "startsWith") (ELit (LString "// medaka_host.mjs "))))))))
(DTypeSig false "edgeTaken" (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "edgeTaken" ((PVar "p") (PTuple (PVar "path") (PVar "written"))) (EBlock (DoLet false false (PVar "own") (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "written") (EVar "text"))) (arm (PCon "Err" PWild) () (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))))) (DoExpr (EIf (EBinOp "||" (EVar "own") (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True")))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader to `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`, which is a file no build wrote; move it, or choose another `-o` name"))))))))
(DTypeSig false "edgeOutNameError" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "edgeOutNameError" ((PVar "p") (PVar "outPath")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "chopExt") (EApp (EVar "baseOf") (EVar "outPath")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".wasm"))) (EVar "outPath"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes a loader beside the wasm and needs `-o` to end in `.wasm`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EIf (EBinOp "||" (EBinOp "==" (EVar "stem") (ELit (LString "medaka_host"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".bytes"))) (EVar "stem"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: --target ")) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString " writes `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mjs` and `"))) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".bytes.mjs` beside the wasm, which would collide with the host module copy or the other loader form; choose a `-o` name other than `medaka_host` or one ending in `.bytes`, got `"))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "`")))) (EVar "None"))))))
(DTypeSig false "writeEdgeLoader" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "writeEdgeLoader" ((PVar "root") (PVar "outPath")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam ((PVar "p")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeTexts") (EVar "p")) (EApp (EVar "baseOf") (EVar "outPath")))) (ELam ((PVar "texts")) (EApp (EApp (EApp (EApp (EVar "writeEdgeFiles") (EVar "root")) (EVar "outPath")) (EVar "p")) (EVar "texts")))))))
(DTypeSig false "edgeTexts" (TyFun (TyCon "TargetProfile") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "edgeTexts" ((PVar "p") (PVar "wasmFile")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "edgeLoader") (EVar "p")) (EVar "wasmFile"))) (ELam ((PVar "sourceForm")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "sourceForm") (EVar "b")))) (EApp (EApp (EVar "edgeBytesLoader") (EVar "p")) (EVar "wasmFile"))))))
(DTypeSig false "writeEdgeFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TargetProfile") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "writeEdgeFiles" ((PVar "root") (PVar "outPath") (PVar "_p") (PTuple (PVar "sourceForm") (PVar "bytesForm"))) (EBlock (DoLet false false (PVar "hostSrc") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "playground/medaka_host.mjs")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "hostSrc")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: cannot read the wasm host module at `")) (EApp (EVar "$core.display") (EVar "hostSrc"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "hostSrc")) (EVar "e")))) (ELit (LString "; set MEDAKA_ROOT to your medaka checkout"))))) (arm (PCon "Ok" (PVar "host")) () (EApp (EVar "firstWriteError") (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "edgeFiles") (EVar "outPath")))) (EListLit (EVar "sourceForm") (EVar "bytesForm") (EVar "host")))))))))
