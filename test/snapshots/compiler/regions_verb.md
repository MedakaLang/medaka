# META
source_lines=83
stages=DESUGAR,MARK
# SOURCE
-- `medaka regions`: the builds it profiles, made as `build` makes them.  The
-- profile and the placement it writes are `tools/regions_cmd.mdk`'s.

import args.{Args, flag}
import driver.build_cmd.{runBuild}
import driver.build_report.{ppBuildReport}
import driver.build_request.{
  BuildOptions(..), BuildPaths(..), BuildTarget(..), defaultBuildOptions
}
import driver.clang_flags.{buildCc}
import driver.cli_args.{requireArgs}
import driver.cli_diagnostics.{reportChildTrees}
import driver.front_gate.{GateAsk(..)}
import driver.install_root.{installedRoot}
import driver.interface_files.{PreludeInputs}
import driver.prelude_sources.{readPreludeSources}
import ir.core_region_sites.{everyFunction}
import support.stage_count.{stageExit}
import support.util.{envOr}
import tools.build_verb.{buildInputFault, selectBuildProfile}
import tools.regions_cmd.{ProfileBuild(..), regionsArgSpec, runRegions}

export
runRegionsCmd : List String -> <IO> Unit
runRegionsCmd argv =
  let a = requireArgs regionsArgSpec argv
  let code = runRegions (profileBuild a) a
  if code == 0 then () else stageExit code

-- A build `medaka regions` runs: the entry [input] with the region sites
-- [which] asks for, at [out]; `Err` says why there is none.
profileBuild : Args ->
  ProfileBuild ->
  String ->
  String ->
  <IO> Result String Unit
profileBuild a which input out = match buildInputFault "regions" input
  Some why => Err why
  None => do
    target <- selectBuildProfile a input
    root <- match target
      TWasm =>
        Err
          "medaka regions: \{input}: the project's target is not a native one, and regions are a native program's"
      TNative => Ok (installedRoot ())
    prelude <- readPreludeSources (root ++ "/stdlib")
    let functions = match which
      WithoutSites => ""
      EveryFunction => everyFunction
    countedBinary a functions input out root prelude

-- `profileBuild`'s build under [root] with the region functions [functions],
-- once the prelude's files are read.
countedBinary : Args ->
  String ->
  String ->
  String ->
  String ->
  PreludeInputs ->
  <IO> Result String Unit
countedBinary a functions input out root prelude =
  reportChildTrees prelude
  let built =
    runBuild
      TNative
      BuildPaths {
        bpRoot = root,
        bpMedaka = envOr "MEDAKA" "medaka",
        bpCc = buildCc (),
        bpInput = input,
        bpOut = out,
      }
      { defaultBuildOptions |
        boConfine = True,
        boRegionFunctions = Some functions,
      }
      (Some GateAsk {
        askAllowInternal = flag "--allow-internal" a,
        askDiagJson = False,
      })
  match built
    Ok _ => Ok ()
    Err report => Err (ppBuildReport report)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("args") ((mem "Args" false) (mem "flag" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "runBuild" false))))
(DUse false (UseGroup ("driver" "build_report") ((mem "ppBuildReport" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildOptions" true) (mem "BuildPaths" true) (mem "BuildTarget" true) (mem "defaultBuildOptions" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "reportChildTrees" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" true))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("ir" "core_region_sites") ((mem "everyFunction" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("tools" "build_verb") ((mem "buildInputFault" false) (mem "selectBuildProfile" false))))
(DUse false (UseGroup ("tools" "regions_cmd") ((mem "ProfileBuild" true) (mem "regionsArgSpec" false) (mem "runRegions" false))))
(DTypeSig true "runRegionsCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runRegionsCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "regionsArgSpec")) (EVar "argv"))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runRegions") (EApp (EVar "profileBuild") (EVar "a"))) (EVar "a"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "profileBuild" (TyFun (TyCon "Args") (TyFun (TyCon "ProfileBuild") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "profileBuild" ((PVar "a") (PVar "which") (PVar "input") (PVar "out")) (EMatch (EApp (EApp (EVar "buildInputFault") (ELit (LString "regions"))) (EVar "input")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input"))) (ELam ((PVar "target")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "target") (arm (PCon "TWasm") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka regions: ")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": the project's target is not a native one, and regions are a native program's"))))) (arm (PCon "TNative") () (EApp (EVar "Ok") (EApp (EVar "installedRoot") (ELit LUnit)))))) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (ELam ((PVar "prelude")) (ELet false (PVar "functions") (EMatch (EVar "which") (arm (PCon "WithoutSites") () (ELit (LString ""))) (arm (PCon "EveryFunction") () (EVar "everyFunction"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "countedBinary") (EVar "a")) (EVar "functions")) (EVar "input")) (EVar "out")) (EVar "root")) (EVar "prelude"))))))))))))
(DTypeSig false "countedBinary" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))))
(DFunDef false "countedBinary" ((PVar "a") (PVar "functions") (PVar "input") (PVar "out") (PVar "root") (PVar "prelude")) (EBlock (DoExpr (EApp (EVar "reportChildTrees") (EVar "prelude"))) (DoLet false false (PVar "built") (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "TNative")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (fa "bpCc" (EApp (EVar "buildCc") (ELit LUnit))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boConfine" (EVar "True")) (fa "boRegionFunctions" (EApp (EVar "Some") (EVar "functions")))))) (EApp (EVar "Some") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (fa "askDiagJson" (EVar "False"))))))) (DoExpr (EMatch (EVar "built") (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "report")) () (EApp (EVar "Err") (EApp (EVar "ppBuildReport") (EVar "report"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("args") ((mem "Args" false) (mem "flag" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "runBuild" false))))
(DUse false (UseGroup ("driver" "build_report") ((mem "ppBuildReport" false))))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildOptions" true) (mem "BuildPaths" true) (mem "BuildTarget" true) (mem "defaultBuildOptions" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "buildCc" false))))
(DUse false (UseGroup ("driver" "cli_args") ((mem "requireArgs" false))))
(DUse false (UseGroup ("driver" "cli_diagnostics") ((mem "reportChildTrees" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" true))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "prelude_sources") ((mem "readPreludeSources" false))))
(DUse false (UseGroup ("ir" "core_region_sites") ((mem "everyFunction" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("tools" "build_verb") ((mem "buildInputFault" false) (mem "selectBuildProfile" false))))
(DUse false (UseGroup ("tools" "regions_cmd") ((mem "ProfileBuild" true) (mem "regionsArgSpec" false) (mem "runRegions" false))))
(DTypeSig true "runRegionsCmd" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runRegionsCmd" ((PVar "argv")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "requireArgs") (EVar "regionsArgSpec")) (EVar "argv"))) (DoLet false false (PVar "code") (EApp (EApp (EVar "runRegions") (EApp (EVar "profileBuild") (EVar "a"))) (EVar "a"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit LUnit) (EApp (EVar "stageExit") (EVar "code"))))))
(DTypeSig false "profileBuild" (TyFun (TyCon "Args") (TyFun (TyCon "ProfileBuild") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "profileBuild" ((PVar "a") (PVar "which") (PVar "input") (PVar "out")) (EMatch (EApp (EApp (EVar "buildInputFault") (ELit (LString "regions"))) (EVar "input")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EVar "why"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectBuildProfile") (EVar "a")) (EVar "input"))) (ELam ((PVar "target")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "target") (arm (PCon "TWasm") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka regions: ")) (EApp (EVar "$core.display") (EVar "input"))) (ELit (LString ": the project's target is not a native one, and regions are a native program's"))))) (arm (PCon "TNative") () (EApp (EVar "Ok") (EApp (EVar "installedRoot") (ELit LUnit)))))) (ELam ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readPreludeSources") (EBinOp "++" (EVar "root") (ELit (LString "/stdlib"))))) (ELam ((PVar "prelude")) (ELet false (PVar "functions") (EMatch (EVar "which") (arm (PCon "WithoutSites") () (ELit (LString ""))) (arm (PCon "EveryFunction") () (EVar "everyFunction"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "countedBinary") (EVar "a")) (EVar "functions")) (EVar "input")) (EVar "out")) (EVar "root")) (EVar "prelude"))))))))))))
(DTypeSig false "countedBinary" (TyFun (TyCon "Args") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))))))
(DFunDef false "countedBinary" ((PVar "a") (PVar "functions") (PVar "input") (PVar "out") (PVar "root") (PVar "prelude")) (EBlock (DoExpr (EApp (EVar "reportChildTrees") (EVar "prelude"))) (DoLet false false (PVar "built") (EApp (EApp (EApp (EApp (EVar "runBuild") (EVar "TNative")) (ERecordCreate "BuildPaths" ((fa "bpRoot" (EVar "root")) (fa "bpMedaka" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA"))) (ELit (LString "medaka")))) (fa "bpCc" (EApp (EVar "buildCc") (ELit LUnit))) (fa "bpInput" (EVar "input")) (fa "bpOut" (EVar "out"))))) (ERecordUpdate (EVar "defaultBuildOptions") ((fa "boConfine" (EVar "True")) (fa "boRegionFunctions" (EApp (EVar "Some") (EVar "functions")))))) (EApp (EVar "Some") (ERecordCreate "GateAsk" ((fa "askAllowInternal" (EApp (EApp (EVar "flag") (ELit (LString "--allow-internal"))) (EVar "a"))) (fa "askDiagJson" (EVar "False"))))))) (DoExpr (EMatch (EVar "built") (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "report")) () (EApp (EVar "Err") (EApp (EVar "ppBuildReport") (EVar "report"))))))))
