# META
source_lines=330
stages=DESUGAR,MARK
# SOURCE
-- `medaka build`: judges the output path, then runs the native build's steps in order.  The
-- program is emitted by a child process, since an emitter keeps its state in global cells and
-- one emission must not see another's; a child that fails, or prints no IR, ends the build
-- with its own diagnostic.

import driver.build_report.{
  BuildReport(..), buildErr, withBuildNotes, withIrScope, withPlanNotes,
  withEnvelopeOk, refusedWith
}
import driver.install_root.{defaultMedakaEmitter}
import driver.scratch_dir.{withBuildScratch, sweepStaleTempDirs}
import driver.build_request.{
  BuildTarget(..), BuildPaths(..), BuildRun(..), BuildOptions(..),
  defaultBuildOptions
}
import driver.clang_flags.{probeClang, clangMissingError}
import driver.build_output.{outputPathFault, couldNotWrite}
import driver.kept_ir.{effectiveKeepIr, keepIrOutcome, labelledIr, keptIrPath}
import driver.link_inputs.{EntryPlace(..), linkInputsOf}
import driver.link_libraries.{shownNote}
import driver.builder_probe.{
  BuilderProbe(..), builderBuildEnv, builderProbe, builderOf, probeTarget
}
import driver.emitter_call.{
  askedEnvelope, stripTrailingUnit, underNoProfile, dropTrailingNewline,
  forwardEmitterStderr, withEmitHalf, withUnitEmit, withStrictEmit,
  withPreludeCompiler, runEmitterFor
}
import driver.prelude_object.{preludeObjOf}
import driver.clang_link.{LinkJob(..), clangLink}
import driver.wasm_build.{runBuildWasm}
import driver.native_abi.{nativeIrMatchesAbi, nativeAbiError}
import support.diag_codes.{DiagCode(..)}
import support.util.{envOr}
import list.{head}
import string.{lines}
import support.stage_count.{forwardStageLines}
import support.timer.{perfEnabled, now, emitPhase}
import driver.search_roots.{targetEntryRoots}
import driver.package_graph.{entryDirOf}
import support.path.{joinPath, canonicalOrSelf}
import driver.front_gate.{GateAsk}
import driver.diagnostics.{Severity(..), mkDiag}
import driver.emit_child.{emitDiagExitCode}

-- The name clang records for the program module.  Under ThinLTO it feeds the
-- module hash that suffixes every promoted local symbol (`f.llvm.<hash>`).  Left
-- to default it is the IR file's path, inside a per-build mktemp directory, and
-- two builds of one program would differ in their symbol tables.
programModuleName : String
programModuleName = "source_filename = \"program.ll\"\n"

-- What the emitter's stdout leaves out of the program a native build links,
-- when the program is split over several objects.  The order is the split's: a
-- prebuilt prelude object wins over units (`preludeObjOf`, `withUnitEmit`).
nativeIrScope : Unit -> <IO> Option String
nativeIrScope () =
  let object = preludeObjOf ()
  if object /= "" then
    Some "the program half only: the prelude's code is in \{object}"
  else if envOr "MEDAKA_BUILD_UNITS" "" == "1" then
    Some
      "the entry's unit only: every other unit was compiled apart (MEDAKA_BUILD_UNITS=1)"
  else
    None

-- Builds [paths] for [target].  Of the options only `boKeepIr`, `boQuietEmit`, `boStamp`,
-- `boConfine` and `boRegionFunctions` are read here (for wasm, the first two); the others are for `runBuildNativeRoots`
-- and `runBuildWasmRoots`.  [frontGate] is `Some` when the emitter child runs the program's
-- front-end gate (`driver/front_gate.frontGate`), as it does for the `build` verb, whose own
-- process does no front-end work; `askDiagJson` has the child also write its verdict as `check
-- --json`'s envelope, read back into `diagEnvelope`.
export
runBuild : BuildTarget ->
  BuildPaths ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuild target paths options frontGate =
  let fault = orElseWith (outputPathFault paths.bpInput paths.bpOut) (_ =>
    keptIrFault target paths options.boKeepIr)
  match fault
    Some why => buildErr why
    None =>
      sweepStaleTempDirs ()
      match target
        TNative => runBuildNative paths options frontGate
        TWasm => runBuildWasm paths options frontGate

-- The refusal of a build whose kept IR would take the place of its own source,
-- an entry that has no `.mdk` suffix.
keptIrFault : BuildTarget -> BuildPaths -> Bool -> <IO> Option String
keptIrFault target paths keepIr =
  let kept = keptIrPath target paths.bpOut
  if effectiveKeepIr keepIr
    && canonicalOrSelf kept == canonicalOrSelf paths.bpInput then
    Some
      "error: the kept IR would replace the source `\{paths.bpInput}`; name another file with `-o`"
  else
    None

runBuildNative : BuildPaths ->
  BuildOptions ->
  Option GateAsk ->
  <IO> Result BuildReport BuildReport
runBuildNative paths options frontGate = withBuildScratch
  (tmpDir => runBuildNativeIn BuildRun {
    brPaths = paths,
    brTmpDir = tmpDir,
    brOptions = options,
    brGate = frontGate,
  })

-- The build verb's own switches and no other: the rest of `BuildOptions` is for the engine
-- entries.  Under `MEDAKA_BUILD_BUILDER=1` a program of a development tree's own project is
-- emitted by the tree's builder, as a test's probe is (`builderOf`), and whole by this
-- compiler's own emitter when the builder does not build it.
runBuildNativeIn : BuildRun -> <IO> Result BuildReport BuildReport
runBuildNativeIn run =
  let paths = run.brPaths
  let options = run.brOptions
  let asked = { defaultBuildOptions |
    boKeepIr = options.boKeepIr,
    boQuietEmit = options.boQuietEmit,
    boStamp = options.boStamp,
    boConfine = options.boConfine,
    boRegionFunctions = options.boRegionFunctions,
  }
  let verbRun = { run | brOptions = asked }
  let builder =
    if envOr builderBuildEnv "" == "1" then
      builderOf paths asked (Some paths.bpInput)
    else
      None
  match builder
    None => runBuildNativeRootsGo verbRun None
    Some probe => match runBuildNativeRootsGo verbRun (Some probe)
      Ok report => Ok report
      Err report =>
        let why = optionOr "" (head (lines report.status))
        ePutStrLn
          "medaka build: the builder did not build \{paths.bpInput} (\{why}); this compiler's own emitter builds it"
        runBuildNativeRootsGo verbRun None

-- A native build whose caller sets every option: `medaka test`'s native engines, which build an
-- entry they wrote in the scratch directory [tmpDir].  Nothing above that entry leads to the
-- real project, so `boExtraRoots` gives its search roots.  `boStrictEmit` makes the emitter
-- child refuse to run when its own binary is stale.
--
-- No front gate is chosen here, and none is a field of `BuildOptions`: `runBuild` supplies the
-- one there is.
export
runBuildNativeRoots : BuildPaths ->
  String ->
  BuildOptions ->
  <IO> Result BuildReport BuildReport
runBuildNativeRoots paths tmpDir options =
  let run = BuildRun {
    brPaths = paths,
    brTmpDir = tmpDir,
    brOptions = options,
    brGate = None,
  }
  underNoProfile (_ => match builderProbe paths options
    None => runBuildNativeRootsGo run None
    Some probe => match runBuildNativeRootsGo run (Some probe)
      Ok report => Ok report
      Err report =>
        let target = optionOr paths.bpInput (probeTarget options)
        let why = optionOr "" (head (lines report.status))
        ePutStrLn
          "medaka test: the builder did not build the probe of \{target} (\{why}); this compiler's own emitter builds it"
        runBuildNativeRootsGo run None)

-- `runBuildNativeRoots` with the emitter child's front-end gate selectable
-- (`runBuild`'s `frontGate`); the exported entry never selects it.  With a
-- [builder] it emits the program, as units.
runBuildNativeRootsGo : BuildRun ->
  Option BuilderProbe ->
  <IO> Result BuildReport BuildReport
runBuildNativeRootsGo run builder =
  let paths = run.brPaths
  let tmpDir = run.brTmpDir
  let options = run.brOptions
  let frontGate = run.brGate
  let root = paths.bpRoot
  let inputAbs = paths.bpInput
  let outPath = paths.bpOut
  let cc = paths.bpCc
  let emitter = joinPath root "compiler/entries/llvm_emit_modules_main.mdk"
  let runtimeP = joinPath root "stdlib/runtime.mdk"
  let preludeP = joinPath root "stdlib/core.mdk"
  let rtC = joinPath root "runtime/medaka_rt.c"
  let compilerDir = joinPath root "compiler"
  let stdlibDir = joinPath root "stdlib"
  -- Both the entry's own directory, for a sibling import, and its project's root, for a dotted
  -- one: the project root alone would lose the sibling whenever a `medaka.toml` lies above the
  -- entry's directory.
  let inputHome = entryDirOf stdlibDir inputAbs
  let inputRoots = targetEntryRoots stdlibDir inputAbs ++ options.boExtraRoots
  let llPath = joinPath tmpDir "program.ll"
  let emitArgsBase =
    [runtimeP, preludeP, inputAbs] ++ inputRoots ++ [compilerDir, stdlibDir]
  let emitter2 = match builder
    Some probe => probe.bbEmitter
    None => envOr "MEDAKA_EMITTER" (defaultMedakaEmitter ())
  let useNative = emitter2 /= ""
  let emitProg0 = if useNative then emitter2 else paths.bpMedaka
  let emitArgs0 =
    if useNative then emitArgsBase else "run" :: emitter :: emitArgsBase
  -- With a prebuilt prelude object on offer the emitter emits the program alone, and declares
  -- what the object defines (`preludeObjOf`).
  let (emitProg1, emitArgs1) =
    if preludeObjOf () == "" then
      (emitProg0, emitArgs0)
    else
      withEmitHalf "program" emitProg0 emitArgs0
  let (emitProg2, emitArgs2) =
    if options.boStrictEmit then
      withStrictEmit emitProg1 emitArgs1
    else
      (emitProg1, emitArgs1)
  let (emitProg3, emitArgs3) =
    if useNative && isNone builder then
      withPreludeCompiler emitProg2 emitArgs2
    else
      (emitProg2, emitArgs2)
  -- A prebuilt prelude object and units are two ways to split the program, and
  -- the object wins: its link line names no unit.
  let (emitProg4, emitArgs4) =
    if (isSome builder || envOr "MEDAKA_BUILD_UNITS" "" == "1")
      && preludeObjOf () == "" then
      withUnitEmit (joinPath tmpDir "units") emitProg3 emitArgs3
    else
      (emitProg3, emitArgs3)
  -- Innermost, so what the builder is given stands over what the steps above
  -- set for this compiler's own emitter.
  let (emitProg, emitArgs) = match builder
    Some probe => ("env", probe.bbEnv ++ [emitProg4] ++ emitArgs4)
    None => (emitProg4, emitArgs4)
  -- The build's packages and the libraries they declare are judged before the
  -- emitter runs, so a fault in them prints alone.
  let place = EntryPlace {
    epStdlibDir = stdlibDir,
    epInput = inputAbs,
    epHome = inputHome,
  }
  match linkInputsOf run place
    Err status => buildErr status
    Ok (projRoot, plan) =>
      -- A note goes to stderr before the emitter's own lines on the plain
      -- route; the `--json` route keeps stderr empty and carries it on the
      -- report.
      each
        (note => ePutStrLn (shownNote note))
        (if options.boQuietEmit then [] else plan.lpNotes)
      let planNotes =
        if options.boQuietEmit then
          map (n => mkDiag SevWarning WFfiLibDirUnused n None) plan.lpNotes
        else
          []
      -- The CLI's `emit` row covers this whole function; `emit-ir`, `rt-obj` and `clang` are its
      -- parts.
      let perfOn = perfEnabled ()
      let tEmit0 = now ()
      let diagPath = joinPath tmpDir "diag.json"
      let emitRes = runEmitterFor run diagPath emitProg emitArgs
      let tEmit1 = now ()
      emitPhase perfOn "emit-ir" (tEmit1 - tEmit0) inputAbs
      withPlanNotes
        planNotes
        (match emitRes
          Err e =>
            buildErr "error: could not run the emitter `\{emitProg}`: \{e}"
          Ok (code, irRaw, emitRaw) =>
            let emitErr = forwardStageLines emitRaw
            let envelope = askedEnvelope frontGate diagPath
            if code == emitDiagExitCode then
              refusedWith envelope (dropTrailingNewline emitErr)
            else if code /= 0 then
              buildErr "error: emitter failed compiling \{inputAbs}\n\{emitErr}"
            else
              -- The child is the build's only typecheck, so its warnings go out here, before clang runs and
              -- before the `built` line.  On the `--json` route the envelope carries them (`boQuietEmit`).
              forwardEmitterStderr options.boQuietEmit emitErr
              let ir = stripTrailingUnit irRaw
              if stringLength ir == 0 then
                buildErr
                  "error: emitter produced empty IR for \{inputAbs}\n\{emitErr}"
              else if not (nativeIrMatchesAbi root ir) then
                buildErr nativeAbiError
              else if isNone (probeClang cc) then
                buildErr (clangMissingError cc)
              else match writeFile llPath (programModuleName ++ ir)
                Err e => buildErr (couldNotWrite "IR" e)
                Ok _ =>
                  -- The IR is copied after the link, whether that succeeded or not: a failed link is when it is
                  -- most wanted.  Two builds that share an output path race for the binary and for the copy;
                  -- copying before the link would let one build win each, and pair a binary with the other's IR.
                  let res =
                    clangLink
                      LinkJob {
                        ljCc = cc,
                        ljRtC = rtC,
                        ljLlPath = llPath,
                        ljOut = outPath,
                        ljInput = inputAbs,
                        ljTmpDir = tmpDir,
                        ljProfile = options.boProfile,
                        ljEmitAgain =
                          _ =>
                            match runEmitterFor run diagPath emitProg emitArgs
                              Ok (0, _, _) => True
                              _ => False,
                      }
                      projRoot
                      plan.lpLibs
                      options.boStamp
                  let (keptIr, keepNotes) =
                    if effectiveKeepIr options.boKeepIr then
                      keepIrOutcome
                        (keptIrPath TNative outPath)
                        (labelledIr (nativeIrScope ()) ir)
                    else
                      (None, [])
                  withEnvelopeOk
                    envelope
                    (withIrScope
                      (nativeIrScope ())
                      (withBuildNotes keptIr "" keepNotes res)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false) (mem "withBuildNotes" false) (mem "withIrScope" false) (mem "withPlanNotes" false) (mem "withEnvelopeOk" false) (mem "refusedWith" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "defaultMedakaEmitter" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "withBuildScratch" false) (mem "sweepStaleTempDirs" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildTarget" true) (mem "BuildPaths" true) (mem "BuildRun" true) (mem "BuildOptions" true) (mem "defaultBuildOptions" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "probeClang" false) (mem "clangMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "outputPathFault" false) (mem "couldNotWrite" false))))
(DUse false (UseGroup ("driver" "kept_ir") ((mem "effectiveKeepIr" false) (mem "keepIrOutcome" false) (mem "labelledIr" false) (mem "keptIrPath" false))))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "EntryPlace" true) (mem "linkInputsOf" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "shownNote" false))))
(DUse false (UseGroup ("driver" "builder_probe") ((mem "BuilderProbe" true) (mem "builderBuildEnv" false) (mem "builderProbe" false) (mem "builderOf" false) (mem "probeTarget" false))))
(DUse false (UseGroup ("driver" "emitter_call") ((mem "askedEnvelope" false) (mem "stripTrailingUnit" false) (mem "underNoProfile" false) (mem "dropTrailingNewline" false) (mem "forwardEmitterStderr" false) (mem "withEmitHalf" false) (mem "withUnitEmit" false) (mem "withStrictEmit" false) (mem "withPreludeCompiler" false) (mem "runEmitterFor" false))))
(DUse false (UseGroup ("driver" "prelude_object") ((mem "preludeObjOf" false))))
(DUse false (UseGroup ("driver" "clang_link") ((mem "LinkJob" true) (mem "clangLink" false))))
(DUse false (UseGroup ("driver" "wasm_build") ((mem "runBuildWasm" false))))
(DUse false (UseGroup ("driver" "native_abi") ((mem "nativeIrMatchesAbi" false) (mem "nativeAbiError" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitDiagExitCode" false))))
(DTypeSig false "programModuleName" (TyCon "String"))
(DFunDef false "programModuleName" () (ELit (LString "source_filename = \"program.ll\"\n")))
(DTypeSig false "nativeIrScope" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nativeIrScope" ((PLit LUnit)) (EBlock (DoLet false false (PVar "object") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoExpr (EIf (EBinOp "/=" (EVar "object") (ELit (LString ""))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the program half only: the prelude's code is in ")) (EApp (EVar "$core.display") (EVar "object"))) (ELit (LString "")))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "1"))) (EApp (EVar "Some") (ELit (LString "the entry's unit only: every other unit was compiled apart (MEDAKA_BUILD_UNITS=1)"))) (EVar "None"))))))
(DTypeSig true "runBuild" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuild" ((PVar "target") (PVar "paths") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "fault") (EApp (EApp (EVar "orElseWith") (EApp (EApp (EVar "outputPathFault") (EFieldAccess (EVar "paths") "bpInput")) (EFieldAccess (EVar "paths") "bpOut"))) (ELam (PWild) (EApp (EApp (EApp (EVar "keptIrFault") (EVar "target")) (EVar "paths")) (EFieldAccess (EVar "options") "boKeepIr"))))) (DoExpr (EMatch (EVar "fault") (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "sweepStaleTempDirs") (ELit LUnit))) (DoExpr (EMatch (EVar "target") (arm (PCon "TNative") () (EApp (EApp (EApp (EVar "runBuildNative") (EVar "paths")) (EVar "options")) (EVar "frontGate"))) (arm (PCon "TWasm") () (EApp (EApp (EApp (EVar "runBuildWasm") (EVar "paths")) (EVar "options")) (EVar "frontGate")))))))))))
(DTypeSig false "keptIrFault" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "keptIrFault" ((PVar "target") (PVar "paths") (PVar "keepIr")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "keptIrPath") (EVar "target")) (EFieldAccess (EVar "paths") "bpOut"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "effectiveKeepIr") (EVar "keepIr")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "kept")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "paths") "bpInput")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the kept IR would replace the source `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpInput"))) (ELit (LString "`; name another file with `-o`")))) (EVar "None")))))
(DTypeSig false "runBuildNative" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNative" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EVar "runBuildNativeIn") (ERecordCreate "BuildRun" ((fa "brPaths" (EVar "paths")) (fa "brTmpDir" (EVar "tmpDir")) (fa "brOptions" (EVar "options")) (fa "brGate" (EVar "frontGate"))))))))
(DTypeSig false "runBuildNativeIn" (TyFun (TyCon "BuildRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "runBuildNativeIn" ((PVar "run")) (EBlock (DoLet false false (PVar "paths") (EFieldAccess (EVar "run") "brPaths")) (DoLet false false (PVar "options") (EFieldAccess (EVar "run") "brOptions")) (DoLet false false (PVar "asked") (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EVar "options") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EVar "options") "boQuietEmit")) (fa "boStamp" (EFieldAccess (EVar "options") "boStamp")) (fa "boConfine" (EFieldAccess (EVar "options") "boConfine")) (fa "boRegionFunctions" (EFieldAccess (EVar "options") "boRegionFunctions"))))) (DoLet false false (PVar "verbRun") (ERecordUpdate (EVar "run") ((fa "brOptions" (EVar "asked"))))) (DoLet false false (PVar "builder") (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "builderBuildEnv")) (ELit (LString ""))) (ELit (LString "1"))) (EApp (EApp (EApp (EVar "builderOf") (EVar "paths")) (EVar "asked")) (EApp (EVar "Some") (EFieldAccess (EVar "paths") "bpInput"))) (EVar "None"))) (DoExpr (EMatch (EVar "builder") (arm (PCon "None") () (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "verbRun")) (EVar "None"))) (arm (PCon "Some" (PVar "probe")) () (EMatch (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "verbRun")) (EApp (EVar "Some") (EVar "probe"))) (arm (PCon "Ok" (PVar "report")) () (EApp (EVar "Ok") (EVar "report"))) (arm (PCon "Err" (PVar "report")) () (EBlock (DoLet false false (PVar "why") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "lines") (EFieldAccess (EVar "report") "status"))))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: the builder did not build ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpInput"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); this compiler's own emitter builds it"))))) (DoExpr (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "verbRun")) (EVar "None")))))))))))
(DTypeSig true "runBuildNativeRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNativeRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EBlock (DoLet false false (PVar "run") (ERecordCreate "BuildRun" ((fa "brPaths" (EVar "paths")) (fa "brTmpDir" (EVar "tmpDir")) (fa "brOptions" (EVar "options")) (fa "brGate" (EVar "None"))))) (DoExpr (EApp (EVar "underNoProfile") (ELam (PWild) (EMatch (EApp (EApp (EVar "builderProbe") (EVar "paths")) (EVar "options")) (arm (PCon "None") () (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "run")) (EVar "None"))) (arm (PCon "Some" (PVar "probe")) () (EMatch (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "run")) (EApp (EVar "Some") (EVar "probe"))) (arm (PCon "Ok" (PVar "report")) () (EApp (EVar "Ok") (EVar "report"))) (arm (PCon "Err" (PVar "report")) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "paths") "bpInput")) (EApp (EVar "probeTarget") (EVar "options")))) (DoLet false false (PVar "why") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "lines") (EFieldAccess (EVar "report") "status"))))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: the builder did not build the probe of ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); this compiler's own emitter builds it"))))) (DoExpr (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "run")) (EVar "None")))))))))))))
(DTypeSig false "runBuildNativeRootsGo" (TyFun (TyCon "BuildRun") (TyFun (TyApp (TyCon "Option") (TyCon "BuilderProbe")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))
(DFunDef false "runBuildNativeRootsGo" ((PVar "run") (PVar "builder")) (EBlock (DoLet false false (PVar "paths") (EFieldAccess (EVar "run") "brPaths")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "run") "brTmpDir")) (DoLet false false (PVar "options") (EFieldAccess (EVar "run") "brOptions")) (DoLet false false (PVar "frontGate") (EFieldAccess (EVar "run") "brGate")) (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "cc") (EFieldAccess (EVar "paths") "bpCc")) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputHome") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "inputAbs"))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "inputAbs")) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.ll")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "emitter2") (EMatch (EVar "builder") (arm (PCon "Some" (PVar "probe")) () (EFieldAccess (EVar "probe") "bbEmitter")) (arm (PCon "None") () (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EFieldAccess (EVar "paths") "bpMedaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg1") (PVar "emitArgs1")) (EIf (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString ""))) (ETuple (EVar "emitProg0") (EVar "emitArgs0")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "program"))) (EVar "emitProg0")) (EVar "emitArgs0")))) (DoLet false false (PTuple (PVar "emitProg2") (PVar "emitArgs2")) (EIf (EFieldAccess (EVar "options") "boStrictEmit") (EApp (EApp (EVar "withStrictEmit") (EVar "emitProg1")) (EVar "emitArgs1")) (ETuple (EVar "emitProg1") (EVar "emitArgs1")))) (DoLet false false (PTuple (PVar "emitProg3") (PVar "emitArgs3")) (EIf (EBinOp "&&" (EVar "useNative") (EApp (EVar "isNone") (EVar "builder"))) (EApp (EApp (EVar "withPreludeCompiler") (EVar "emitProg2")) (EVar "emitArgs2")) (ETuple (EVar "emitProg2") (EVar "emitArgs2")))) (DoLet false false (PTuple (PVar "emitProg4") (PVar "emitArgs4")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EVar "builder")) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString "")))) (EApp (EApp (EApp (EVar "withUnitEmit") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "units")))) (EVar "emitProg3")) (EVar "emitArgs3")) (ETuple (EVar "emitProg3") (EVar "emitArgs3")))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EMatch (EVar "builder") (arm (PCon "Some" (PVar "probe")) () (ETuple (ELit (LString "env")) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "probe") "bbEnv") (EListLit (EVar "emitProg4"))) (EVar "emitArgs4")))) (arm (PCon "None") () (ETuple (EVar "emitProg4") (EVar "emitArgs4"))))) (DoLet false false (PVar "place") (ERecordCreate "EntryPlace" ((fa "epStdlibDir" (EVar "stdlibDir")) (fa "epInput" (EVar "inputAbs")) (fa "epHome" (EVar "inputHome"))))) (DoExpr (EMatch (EApp (EApp (EVar "linkInputsOf") (EVar "run")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "buildErr") (EVar "status"))) (arm (PCon "Ok" (PTuple (PVar "projRoot") (PVar "plan"))) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "note")) (EApp (EVar "ePutStrLn") (EApp (EVar "shownNote") (EVar "note"))))) (EIf (EFieldAccess (EVar "options") "boQuietEmit") (EListLit) (EFieldAccess (EVar "plan") "lpNotes")))) (DoLet false false (PVar "planNotes") (EIf (EFieldAccess (EVar "options") "boQuietEmit") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WFfiLibDirUnused")) (EVar "n")) (EVar "None")))) (EFieldAccess (EVar "plan") "lpNotes")) (EListLit))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "tEmit0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitRes") (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "run")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs"))) (DoLet false false (PVar "tEmit1") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit-ir"))) (EBinOp "-" (EVar "tEmit1") (EVar "tEmit0"))) (EVar "inputAbs"))) (DoExpr (EApp (EApp (EVar "withPlanNotes") (EVar "planNotes")) (EMatch (EVar "emitRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EIf (EApp (EVar "isNone") (EApp (EVar "probeClang") (EVar "cc"))) (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc"))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EBinOp "++" (EVar "programModuleName") (EVar "ir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "clangLink") (ERecordCreate "LinkJob" ((fa "ljCc" (EVar "cc")) (fa "ljRtC" (EVar "rtC")) (fa "ljLlPath" (EVar "llPath")) (fa "ljOut" (EVar "outPath")) (fa "ljInput" (EVar "inputAbs")) (fa "ljTmpDir" (EVar "tmpDir")) (fa "ljProfile" (EFieldAccess (EVar "options") "boProfile")) (fa "ljEmitAgain" (ELam (PWild) (EMatch (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "run")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (EVar "projRoot")) (EFieldAccess (EVar "plan") "lpLibs")) (EFieldAccess (EVar "options") "boStamp"))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EApp (EApp (EVar "keptIrPath") (EVar "TNative")) (EVar "outPath"))) (EApp (EApp (EVar "labelledIr") (EApp (EVar "nativeIrScope") (ELit LUnit))) (EVar "ir"))) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EVar "withIrScope") (EApp (EVar "nativeIrScope") (ELit LUnit))) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false) (mem "withBuildNotes" false) (mem "withIrScope" false) (mem "withPlanNotes" false) (mem "withEnvelopeOk" false) (mem "refusedWith" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "defaultMedakaEmitter" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "withBuildScratch" false) (mem "sweepStaleTempDirs" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildTarget" true) (mem "BuildPaths" true) (mem "BuildRun" true) (mem "BuildOptions" true) (mem "defaultBuildOptions" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "probeClang" false) (mem "clangMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "outputPathFault" false) (mem "couldNotWrite" false))))
(DUse false (UseGroup ("driver" "kept_ir") ((mem "effectiveKeepIr" false) (mem "keepIrOutcome" false) (mem "labelledIr" false) (mem "keptIrPath" false))))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "EntryPlace" true) (mem "linkInputsOf" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "shownNote" false))))
(DUse false (UseGroup ("driver" "builder_probe") ((mem "BuilderProbe" true) (mem "builderBuildEnv" false) (mem "builderProbe" false) (mem "builderOf" false) (mem "probeTarget" false))))
(DUse false (UseGroup ("driver" "emitter_call") ((mem "askedEnvelope" false) (mem "stripTrailingUnit" false) (mem "underNoProfile" false) (mem "dropTrailingNewline" false) (mem "forwardEmitterStderr" false) (mem "withEmitHalf" false) (mem "withUnitEmit" false) (mem "withStrictEmit" false) (mem "withPreludeCompiler" false) (mem "runEmitterFor" false))))
(DUse false (UseGroup ("driver" "prelude_object") ((mem "preludeObjOf" false))))
(DUse false (UseGroup ("driver" "clang_link") ((mem "LinkJob" true) (mem "clangLink" false))))
(DUse false (UseGroup ("driver" "wasm_build") ((mem "runBuildWasm" false))))
(DUse false (UseGroup ("driver" "native_abi") ((mem "nativeIrMatchesAbi" false) (mem "nativeAbiError" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "forwardStageLines" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitDiagExitCode" false))))
(DTypeSig false "programModuleName" (TyCon "String"))
(DFunDef false "programModuleName" () (ELit (LString "source_filename = \"program.ll\"\n")))
(DTypeSig false "nativeIrScope" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nativeIrScope" ((PLit LUnit)) (EBlock (DoLet false false (PVar "object") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoExpr (EIf (EBinOp "/=" (EVar "object") (ELit (LString ""))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the program half only: the prelude's code is in ")) (EApp (EVar "$core.display") (EVar "object"))) (ELit (LString "")))) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "1"))) (EApp (EVar "Some") (ELit (LString "the entry's unit only: every other unit was compiled apart (MEDAKA_BUILD_UNITS=1)"))) (EVar "None"))))))
(DTypeSig true "runBuild" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "runBuild" ((PVar "target") (PVar "paths") (PVar "options") (PVar "frontGate")) (EBlock (DoLet false false (PVar "fault") (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EVar "outputPathFault") (EFieldAccess (EVar "paths") "bpInput")) (EFieldAccess (EVar "paths") "bpOut"))) (ELam (PWild) (EApp (EApp (EApp (EVar "keptIrFault") (EVar "target")) (EVar "paths")) (EFieldAccess (EVar "options") "boKeepIr"))))) (DoExpr (EMatch (EVar "fault") (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EVar "sweepStaleTempDirs") (ELit LUnit))) (DoExpr (EMatch (EVar "target") (arm (PCon "TNative") () (EApp (EApp (EApp (EVar "runBuildNative") (EVar "paths")) (EVar "options")) (EVar "frontGate"))) (arm (PCon "TWasm") () (EApp (EApp (EApp (EVar "runBuildWasm") (EVar "paths")) (EVar "options")) (EVar "frontGate")))))))))))
(DTypeSig false "keptIrFault" (TyFun (TyCon "BuildTarget") (TyFun (TyCon "BuildPaths") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "keptIrFault" ((PVar "target") (PVar "paths") (PVar "keepIr")) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "keptIrPath") (EVar "target")) (EFieldAccess (EVar "paths") "bpOut"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "effectiveKeepIr") (EVar "keepIr")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "kept")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "paths") "bpInput")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "error: the kept IR would replace the source `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpInput"))) (ELit (LString "`; name another file with `-o`")))) (EVar "None")))))
(DTypeSig false "runBuildNative" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "BuildOptions") (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNative" ((PVar "paths") (PVar "options") (PVar "frontGate")) (EApp (EVar "withBuildScratch") (ELam ((PVar "tmpDir")) (EApp (EVar "runBuildNativeIn") (ERecordCreate "BuildRun" ((fa "brPaths" (EVar "paths")) (fa "brTmpDir" (EVar "tmpDir")) (fa "brOptions" (EVar "options")) (fa "brGate" (EVar "frontGate"))))))))
(DTypeSig false "runBuildNativeIn" (TyFun (TyCon "BuildRun") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "runBuildNativeIn" ((PVar "run")) (EBlock (DoLet false false (PVar "paths") (EFieldAccess (EVar "run") "brPaths")) (DoLet false false (PVar "options") (EFieldAccess (EVar "run") "brOptions")) (DoLet false false (PVar "asked") (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boKeepIr" (EFieldAccess (EVar "options") "boKeepIr")) (fa "boQuietEmit" (EFieldAccess (EVar "options") "boQuietEmit")) (fa "boStamp" (EFieldAccess (EVar "options") "boStamp")) (fa "boConfine" (EFieldAccess (EVar "options") "boConfine")) (fa "boRegionFunctions" (EFieldAccess (EVar "options") "boRegionFunctions"))))) (DoLet false false (PVar "verbRun") (ERecordUpdate (EVar "run") ((fa "brOptions" (EVar "asked"))))) (DoLet false false (PVar "builder") (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (EVar "builderBuildEnv")) (ELit (LString ""))) (ELit (LString "1"))) (EApp (EApp (EApp (EVar "builderOf") (EVar "paths")) (EVar "asked")) (EApp (EVar "Some") (EFieldAccess (EVar "paths") "bpInput"))) (EVar "None"))) (DoExpr (EMatch (EVar "builder") (arm (PCon "None") () (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "verbRun")) (EVar "None"))) (arm (PCon "Some" (PVar "probe")) () (EMatch (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "verbRun")) (EApp (EVar "Some") (EVar "probe"))) (arm (PCon "Ok" (PVar "report")) () (EApp (EVar "Ok") (EVar "report"))) (arm (PCon "Err" (PVar "report")) () (EBlock (DoLet false false (PVar "why") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "lines") (EFieldAccess (EVar "report") "status"))))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka build: the builder did not build ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "paths") "bpInput"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); this compiler's own emitter builds it"))))) (DoExpr (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "verbRun")) (EVar "None")))))))))))
(DTypeSig true "runBuildNativeRoots" (TyFun (TyCon "BuildPaths") (TyFun (TyCon "String") (TyFun (TyCon "BuildOptions") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "runBuildNativeRoots" ((PVar "paths") (PVar "tmpDir") (PVar "options")) (EBlock (DoLet false false (PVar "run") (ERecordCreate "BuildRun" ((fa "brPaths" (EVar "paths")) (fa "brTmpDir" (EVar "tmpDir")) (fa "brOptions" (EVar "options")) (fa "brGate" (EVar "None"))))) (DoExpr (EApp (EVar "underNoProfile") (ELam (PWild) (EMatch (EApp (EApp (EVar "builderProbe") (EVar "paths")) (EVar "options")) (arm (PCon "None") () (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "run")) (EVar "None"))) (arm (PCon "Some" (PVar "probe")) () (EMatch (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "run")) (EApp (EVar "Some") (EVar "probe"))) (arm (PCon "Ok" (PVar "report")) () (EApp (EVar "Ok") (EVar "report"))) (arm (PCon "Err" (PVar "report")) () (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "paths") "bpInput")) (EApp (EVar "probeTarget") (EVar "options")))) (DoLet false false (PVar "why") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "lines") (EFieldAccess (EVar "report") "status"))))) (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka test: the builder did not build the probe of ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); this compiler's own emitter builds it"))))) (DoExpr (EApp (EApp (EVar "runBuildNativeRootsGo") (EVar "run")) (EVar "None")))))))))))))
(DTypeSig false "runBuildNativeRootsGo" (TyFun (TyCon "BuildRun") (TyFun (TyApp (TyCon "Option") (TyCon "BuilderProbe")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))
(DFunDef false "runBuildNativeRootsGo" ((PVar "run") (PVar "builder")) (EBlock (DoLet false false (PVar "paths") (EFieldAccess (EVar "run") "brPaths")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "run") "brTmpDir")) (DoLet false false (PVar "options") (EFieldAccess (EVar "run") "brOptions")) (DoLet false false (PVar "frontGate") (EFieldAccess (EVar "run") "brGate")) (DoLet false false (PVar "root") (EFieldAccess (EVar "paths") "bpRoot")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "paths") "bpInput")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "paths") "bpOut")) (DoLet false false (PVar "cc") (EFieldAccess (EVar "paths") "bpCc")) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk")))) (DoLet false false (PVar "runtimeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/runtime.mdk")))) (DoLet false false (PVar "preludeP") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib/core.mdk")))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "compilerDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "compiler")))) (DoLet false false (PVar "stdlibDir") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "stdlib")))) (DoLet false false (PVar "inputHome") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "inputAbs"))) (DoLet false false (PVar "inputRoots") (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "inputAbs")) (EFieldAccess (EVar "options") "boExtraRoots"))) (DoLet false false (PVar "llPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "program.ll")))) (DoLet false false (PVar "emitArgsBase") (EBinOp "++" (EBinOp "++" (EListLit (EVar "runtimeP") (EVar "preludeP") (EVar "inputAbs")) (EVar "inputRoots")) (EListLit (EVar "compilerDir") (EVar "stdlibDir")))) (DoLet false false (PVar "emitter2") (EMatch (EVar "builder") (arm (PCon "Some" (PVar "probe")) () (EFieldAccess (EVar "probe") "bbEmitter")) (arm (PCon "None") () (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (EApp (EVar "defaultMedakaEmitter") (ELit LUnit)))))) (DoLet false false (PVar "useNative") (EBinOp "/=" (EVar "emitter2") (ELit (LString "")))) (DoLet false false (PVar "emitProg0") (EIf (EVar "useNative") (EVar "emitter2") (EFieldAccess (EVar "paths") "bpMedaka"))) (DoLet false false (PVar "emitArgs0") (EIf (EVar "useNative") (EVar "emitArgsBase") (EBinOp "::" (ELit (LString "run")) (EBinOp "::" (EVar "emitter") (EVar "emitArgsBase"))))) (DoLet false false (PTuple (PVar "emitProg1") (PVar "emitArgs1")) (EIf (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString ""))) (ETuple (EVar "emitProg0") (EVar "emitArgs0")) (EApp (EApp (EApp (EVar "withEmitHalf") (ELit (LString "program"))) (EVar "emitProg0")) (EVar "emitArgs0")))) (DoLet false false (PTuple (PVar "emitProg2") (PVar "emitArgs2")) (EIf (EFieldAccess (EVar "options") "boStrictEmit") (EApp (EApp (EVar "withStrictEmit") (EVar "emitProg1")) (EVar "emitArgs1")) (ETuple (EVar "emitProg1") (EVar "emitArgs1")))) (DoLet false false (PTuple (PVar "emitProg3") (PVar "emitArgs3")) (EIf (EBinOp "&&" (EVar "useNative") (EApp (EVar "isNone") (EVar "builder"))) (EApp (EApp (EVar "withPreludeCompiler") (EVar "emitProg2")) (EVar "emitArgs2")) (ETuple (EVar "emitProg2") (EVar "emitArgs2")))) (DoLet false false (PTuple (PVar "emitProg4") (PVar "emitArgs4")) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EVar "builder")) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_BUILD_UNITS"))) (ELit (LString ""))) (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "preludeObjOf") (ELit LUnit)) (ELit (LString "")))) (EApp (EApp (EApp (EVar "withUnitEmit") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "units")))) (EVar "emitProg3")) (EVar "emitArgs3")) (ETuple (EVar "emitProg3") (EVar "emitArgs3")))) (DoLet false false (PTuple (PVar "emitProg") (PVar "emitArgs")) (EMatch (EVar "builder") (arm (PCon "Some" (PVar "probe")) () (ETuple (ELit (LString "env")) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "probe") "bbEnv") (EListLit (EVar "emitProg4"))) (EVar "emitArgs4")))) (arm (PCon "None") () (ETuple (EVar "emitProg4") (EVar "emitArgs4"))))) (DoLet false false (PVar "place") (ERecordCreate "EntryPlace" ((fa "epStdlibDir" (EVar "stdlibDir")) (fa "epInput" (EVar "inputAbs")) (fa "epHome" (EVar "inputHome"))))) (DoExpr (EMatch (EApp (EApp (EVar "linkInputsOf") (EVar "run")) (EVar "place")) (arm (PCon "Err" (PVar "status")) () (EApp (EVar "buildErr") (EVar "status"))) (arm (PCon "Ok" (PTuple (PVar "projRoot") (PVar "plan"))) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "note")) (EApp (EVar "ePutStrLn") (EApp (EVar "shownNote") (EVar "note"))))) (EIf (EFieldAccess (EVar "options") "boQuietEmit") (EListLit) (EFieldAccess (EVar "plan") "lpNotes")))) (DoLet false false (PVar "planNotes") (EIf (EFieldAccess (EVar "options") "boQuietEmit") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevWarning")) (EVar "WFfiLibDirUnused")) (EVar "n")) (EVar "None")))) (EFieldAccess (EVar "plan") "lpNotes")) (EListLit))) (DoLet false false (PVar "perfOn") (EApp (EVar "perfEnabled") (ELit LUnit))) (DoLet false false (PVar "tEmit0") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "diagPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "diag.json")))) (DoLet false false (PVar "emitRes") (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "run")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs"))) (DoLet false false (PVar "tEmit1") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "emit-ir"))) (EBinOp "-" (EVar "tEmit1") (EVar "tEmit0"))) (EVar "inputAbs"))) (DoExpr (EApp (EApp (EVar "withPlanNotes") (EVar "planNotes")) (EMatch (EVar "emitRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not run the emitter `")) (EApp (EVar "$core.display") (EVar "emitProg"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "irRaw") (PVar "emitRaw"))) () (EBlock (DoLet false false (PVar "emitErr") (EApp (EVar "forwardStageLines") (EVar "emitRaw"))) (DoLet false false (PVar "envelope") (EApp (EApp (EVar "askedEnvelope") (EVar "frontGate")) (EVar "diagPath"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (EVar "emitDiagExitCode")) (EApp (EApp (EVar "refusedWith") (EVar "envelope")) (EApp (EVar "dropTrailingNewline") (EVar "emitErr"))) (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter failed compiling ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EBlock (DoExpr (EApp (EApp (EVar "forwardEmitterStderr") (EFieldAccess (EVar "options") "boQuietEmit")) (EVar "emitErr"))) (DoLet false false (PVar "ir") (EApp (EVar "stripTrailingUnit") (EVar "irRaw"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "stringLength") (EVar "ir")) (ELit (LInt 0))) (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter produced empty IR for ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "emitErr"))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "nativeIrMatchesAbi") (EVar "root")) (EVar "ir"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EIf (EApp (EVar "isNone") (EApp (EVar "probeClang") (EVar "cc"))) (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc"))) (EMatch (EApp (EApp (EVar "writeFile") (EVar "llPath")) (EBinOp "++" (EVar "programModuleName") (EVar "ir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "IR"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EVar "clangLink") (ERecordCreate "LinkJob" ((fa "ljCc" (EVar "cc")) (fa "ljRtC" (EVar "rtC")) (fa "ljLlPath" (EVar "llPath")) (fa "ljOut" (EVar "outPath")) (fa "ljInput" (EVar "inputAbs")) (fa "ljTmpDir" (EVar "tmpDir")) (fa "ljProfile" (EFieldAccess (EVar "options") "boProfile")) (fa "ljEmitAgain" (ELam (PWild) (EMatch (EApp (EApp (EApp (EApp (EVar "runEmitterFor") (EVar "run")) (EVar "diagPath")) (EVar "emitProg")) (EVar "emitArgs")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (EVar "projRoot")) (EFieldAccess (EVar "plan") "lpLibs")) (EFieldAccess (EVar "options") "boStamp"))) (DoLet false false (PTuple (PVar "keptIr") (PVar "keepNotes")) (EIf (EApp (EVar "effectiveKeepIr") (EFieldAccess (EVar "options") "boKeepIr")) (EApp (EApp (EVar "keepIrOutcome") (EApp (EApp (EVar "keptIrPath") (EVar "TNative")) (EVar "outPath"))) (EApp (EApp (EVar "labelledIr") (EApp (EVar "nativeIrScope") (ELit LUnit))) (EVar "ir"))) (ETuple (EVar "None") (EListLit)))) (DoExpr (EApp (EApp (EVar "withEnvelopeOk") (EVar "envelope")) (EApp (EApp (EVar "withIrScope") (EApp (EVar "nativeIrScope") (ELit LUnit))) (EApp (EApp (EApp (EApp (EVar "withBuildNotes") (EVar "keptIr")) (ELit (LString ""))) (EVar "keepNotes")) (EVar "res")))))))))))))))))))))))))))
