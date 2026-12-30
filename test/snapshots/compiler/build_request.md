# META
source_lines=115
stages=DESUGAR,MARK
# SOURCE
-- What a build is asked for: its target, the files and programs it touches, and its switches.

import driver.install_root.{installedRoot}
import driver.clang_flags.{buildCc, BuildProfile(..)}
import driver.front_gate.{GateAsk}
import support.util.{envOr}
import support.path.{joinPath}
import types.target_profile.{TargetProfile}

-- Backend target: TNative = the LLVM/clang native binary (default); TWasm =
-- WasmGC via the wasm_emit entry + wasm-tools assemble/validate.
public export data BuildTarget = TNative | TWasm

-- BuildPaths:
--   bpRoot   = the install root the assets lie under
--   bpMedaka = the medaka executable, which runs the emitter when there is no emitter binary
--   bpCc     = the C compiler
--   bpInput  = the absolute path of the entry
--   bpOut    = the output path
public export data BuildPaths = BuildPaths {
  bpRoot : String,
  bpMedaka : String,
  bpCc : String,
  bpInput : String,
  bpOut : String,
}

-- BuildOptions:
--   boKeepIr = `--keep-ir` was given (or MEDAKA_KEEP_IR: `effectiveKeepIr`)
--   boQuietEmit = the `--json` route, whose stderr stays empty: the child's diagnostics reach
--              stdout as the envelope it writes (`diagEnvelope`), and a failing emit's text
--              through the report's `status`.
--   boStamp  = `--stamp-build`: link an object that gives the binary's `buildCommit`,
--              `buildFingerprint` and `buildDate` their strings (`provenanceObject`).  The
--              wasm target has no such object and ignores it.
--   boExtraRoots = search roots after the entry's own; the engine entries only
--              (`runBuildNativeRoots`, `runBuildWasmRoots`).
--   boStrictEmit = `MEDAKA_STRICT=1` for the emitter child; the engine entries only.
--   boProfile = which clang flags the link takes; native only.
--   boRealTarget = the sibling target a synthesized test entry drives, handed to the emitter
--              child; the engine entries only.
--   boStandIns = the file of stand-in rows of a group build
--              (`driver/emit_child.standInText`), handed to the emitter child the same way.
--   boConfine = the binary holds itself to the manifest of its `main` before `main` runs
--              (`driver.confine_profile`); the build verb alone sets it, and `--no-confine`
--              unsets it.  Native only.
--   boHostProfile = the profile the emitter child checks the program against, when it is not
--              the selected one: a test probe's own host.
--   boRegionFunctions = the functions the emitter child makes region sites, as
--              `MEDAKA_REGION_FUNCTIONS` writes them
--              (`driver.region_placement.regionFunctionsFor`); `None` hands on what this
--              process's environment holds.  The build verb and `medaka regions` set it.
--              Native only.
public export data BuildOptions = BuildOptions {
  boKeepIr : Bool,
  boQuietEmit : Bool,
  boStamp : Bool,
  boExtraRoots : List String,
  boStrictEmit : Bool,
  boProfile : BuildProfile,
  boRealTarget : Option String,
  boStandIns : Option String,
  boConfine : Bool,
  boHostProfile : Option TargetProfile,
  boRegionFunctions : Option String,
}

-- One build under way: what it was asked for, the scratch directory it works in, and what
-- its emitter child gates (`driver/front_gate.frontGate`), `None` for an ungated child.
public export data BuildRun = BuildRun {
  brPaths : BuildPaths,
  brTmpDir : String,
  brOptions : BuildOptions,
  brGate : Option GateAsk,
}

-- Every switch off; a caller overrides only what it needs.
export
defaultBuildOptions : BuildOptions
defaultBuildOptions = BuildOptions {
  boKeepIr = False,
  boQuietEmit = False,
  boStamp = False,
  boExtraRoots = [],
  boStrictEmit = False,
  boProfile = BuildNormal,
  boRealTarget = None,
  boStandIns = None,
  boConfine = False,
  boHostProfile = None,
  boRegionFunctions = None,
}

-- The `BuildPaths` of a compiled engine's probe build: root, `medaka` and `cc`
-- come from the environment, the entry and output vary per caller.
export
probeBuildPaths : String -> String -> <IO> BuildPaths
probeBuildPaths input out =
  let root = installedRoot ()
  BuildPaths {
    bpRoot = root,
    bpMedaka = envOr "MEDAKA" (joinPath root "medaka"),
    bpCc = buildCc (),
    bpInput = input,
    bpOut = out,
  }

-- What `medaka test`'s compiled engines ask for: a probe link, with the child's
-- staleness check strict.
export
probeBuildOptions : BuildOptions
probeBuildOptions = { defaultBuildOptions |
  boStrictEmit = True,
  boProfile = BuildProbe,
}
# DESUGAR
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false) (mem "BuildProfile" true))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false))))
(DData Public "BuildTarget" () ((variant "TNative" (ConPos)) (variant "TWasm" (ConPos))) ())
(DData Public "BuildPaths" () ((variant "BuildPaths" (ConNamed (field "bpRoot" (TyCon "String")) (field "bpMedaka" (TyCon "String")) (field "bpCc" (TyCon "String")) (field "bpInput" (TyCon "String")) (field "bpOut" (TyCon "String"))))) ())
(DData Public "BuildOptions" () ((variant "BuildOptions" (ConNamed (field "boKeepIr" (TyCon "Bool")) (field "boQuietEmit" (TyCon "Bool")) (field "boStamp" (TyCon "Bool")) (field "boExtraRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "boStrictEmit" (TyCon "Bool")) (field "boProfile" (TyCon "BuildProfile")) (field "boRealTarget" (TyApp (TyCon "Option") (TyCon "String"))) (field "boStandIns" (TyApp (TyCon "Option") (TyCon "String"))) (field "boConfine" (TyCon "Bool")) (field "boHostProfile" (TyApp (TyCon "Option") (TyCon "TargetProfile"))) (field "boRegionFunctions" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "BuildRun" () ((variant "BuildRun" (ConNamed (field "brPaths" (TyCon "BuildPaths")) (field "brTmpDir" (TyCon "String")) (field "brOptions" (TyCon "BuildOptions")) (field "brGate" (TyApp (TyCon "Option") (TyCon "GateAsk")))))) ())
(DTypeSig true "defaultBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "defaultBuildOptions" () (ERecordCreate "BuildOptions" ((fa "boKeepIr" (EVar "False")) (fa "boQuietEmit" (EVar "False")) (fa "boStamp" (EVar "False")) (fa "boExtraRoots" (EListLit)) (fa "boStrictEmit" (EVar "False")) (fa "boProfile" (EVar "BuildNormal")) (fa "boRealTarget" (EVar "None")) (fa "boStandIns" (EVar "None")) (fa "boConfine" (EVar "False")) (fa "boHostProfile" (EVar "None")) (fa "boRegionFunctions" (EVar "None")))))
(DTypeSig true "probeBuildPaths" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildPaths")))))
(DFunDef false "probeBuildPaths" ((PVar "input") (PVar "out")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka"))))) (fa "bpCc" (EApp (EVar "buildCc") (ELit LUnit))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out")))))))
(DTypeSig true "probeBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "probeBuildOptions" () (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boStrictEmit" (EVar "True")) (fa "boProfile" (EVar "BuildProbe")))))
# MARK
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false) (mem "BuildProfile" true))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" false))))
(DData Public "BuildTarget" () ((variant "TNative" (ConPos)) (variant "TWasm" (ConPos))) ())
(DData Public "BuildPaths" () ((variant "BuildPaths" (ConNamed (field "bpRoot" (TyCon "String")) (field "bpMedaka" (TyCon "String")) (field "bpCc" (TyCon "String")) (field "bpInput" (TyCon "String")) (field "bpOut" (TyCon "String"))))) ())
(DData Public "BuildOptions" () ((variant "BuildOptions" (ConNamed (field "boKeepIr" (TyCon "Bool")) (field "boQuietEmit" (TyCon "Bool")) (field "boStamp" (TyCon "Bool")) (field "boExtraRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "boStrictEmit" (TyCon "Bool")) (field "boProfile" (TyCon "BuildProfile")) (field "boRealTarget" (TyApp (TyCon "Option") (TyCon "String"))) (field "boStandIns" (TyApp (TyCon "Option") (TyCon "String"))) (field "boConfine" (TyCon "Bool")) (field "boHostProfile" (TyApp (TyCon "Option") (TyCon "TargetProfile"))) (field "boRegionFunctions" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "BuildRun" () ((variant "BuildRun" (ConNamed (field "brPaths" (TyCon "BuildPaths")) (field "brTmpDir" (TyCon "String")) (field "brOptions" (TyCon "BuildOptions")) (field "brGate" (TyApp (TyCon "Option") (TyCon "GateAsk")))))) ())
(DTypeSig true "defaultBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "defaultBuildOptions" () (ERecordCreate "BuildOptions" ((fa "boKeepIr" (EVar "False")) (fa "boQuietEmit" (EVar "False")) (fa "boStamp" (EVar "False")) (fa "boExtraRoots" (EListLit)) (fa "boStrictEmit" (EVar "False")) (fa "boProfile" (EVar "BuildNormal")) (fa "boRealTarget" (EVar "None")) (fa "boStandIns" (EVar "None")) (fa "boConfine" (EVar "False")) (fa "boHostProfile" (EVar "None")) (fa "boRegionFunctions" (EVar "None")))))
(DTypeSig true "probeBuildPaths" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "BuildPaths")))))
(DFunDef false "probeBuildPaths" ((PVar "input") (PVar "out")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "installedRoot") (ELit LUnit))) (DoExpr (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka"))))) (fa "bpCc" (EApp (EVar "buildCc") (ELit LUnit))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out")))))))
(DTypeSig true "probeBuildOptions" (TyCon "BuildOptions"))
(DFunDef false "probeBuildOptions" () (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boStrictEmit" (EVar "True")) (fa "boProfile" (EVar "BuildProbe")))))
