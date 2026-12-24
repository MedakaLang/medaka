# META
source_lines=510
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/native_probe.mdk — one native probe build for all the native
-- arms of a file under `medaka test`.
--
-- Each native engine (`native_doctest.mdk`, `native_test_decls.mdk`,
-- `native_props.mdk`) compiles the target's verbatim source plus its own
-- bindings into a probe of its own.  This module builds ONE program holding
-- every arm's bindings beside the target source once, and runs that binary
-- once per arm: a `main` reads a nonce-named environment variable and runs the
-- one section it names.  One process per section keeps what the separate
-- probes gave each arm: its own globals, its own stdout transcript, and an
-- abort that ends only that arm.  Each section is read back by its own
-- engine's decoder under its own sentinel prefix.
--
-- The selector is an environment variable, not an argument, so the program
-- under test still sees the empty `args ()` it sees in a per-arm probe.  The
-- merged program and every fallback probe are built for one backend
-- (`tools/probe_backend.mdk`).
--
-- Two fallbacks give back exactly what the per-arm probes report:
--   * the merged program does not build: every arm runs its own probe, so each
--     reports its own build error, and an error in bindings only one arm adds
--     does not fail the others;
--   * a section's run prints none of its sentinels: that arm runs its own
--     probe.  The native backend can force a top-level nullary binding before
--     `main` runs, depending on the binding's shape, so an arm's binding that
--     panics can end another section's run at startup.

import frontend.ast.{Decl, Expr}
import driver.build_cmd.{
  makeTempDir,
  ScratchProbe(..),
  scratchProbeManifest,
  cleanupTempDir,
  probeBuildPaths,
  BuildOptions(..),
  probeBuildOptions,
}
import driver.loader.{targetEntryRoots}
import support.path.{dirOf, joinPath, baseOf}
import support.util.{anyList, joinNl, splitNl, startsWith, listLen}
import list.{zip}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert}
import tools.probe_backend.{
  ProbeBackend,
  buildProbe,
  probeBackendOf,
  probeLinksLibraries,
  probeNamed,
  runProbeWith,
}
import tools.probe_transcript.{
  Region,
  Section(..),
  Splice,
  declsStart,
  linesIn,
  freshProbeNonce,
  mintNonce,
  probeNameNonce,
  runtimeAlias,
  runtimeDependencyName,
  runtimeShimModule,
  envAlias,
  envShimModule,
  spliceAfter,
  withRegions,
  withTarget,
}
import tools.doctest.{
  DoctestBatch(..), Engine, ExResult, RunResult(..), buildDetailsFrom
}
import tools.native_doctest.{
  doctestProbePrefixes,
  doctestRendered,
  doctestRegions,
  doctestSection,
  runNativeDoctests,
}
import tools.native_test_decls.{
  runNativeTests,
  testProbePrefixes,
  testRegions,
  testResultsResumed,
  testSection,
}
import tools.native_props.{
  NativePropPlan,
  nativePropsSettled,
  planNativePropRequests,
  propProbePrefixes,
  propRegions,
  propResultsFromRun,
  propSection,
  runNativePlannedPropRequests,
  runNativePropPlan,
}
import tools.prop_plan.{PlanModule}
import tools.prop_runner.{PropResult, PropRequest}

-- The backend that built the probe, the doctest phase's result, the property
-- rows, the ordinary `test "…"` results, and one result list per test pinned as
-- an expected error, in the order those tests were given.
public export data NativeArmResults =
  NativeArmResults ProbeBackend RunResult (List PropResult) (List ExResult) (List (List ExResult))

-- The merged probe's results when [engine] built it.  A probe one backend
-- built never stands for another engine's run.
export
armResultsFor : Engine -> Option NativeArmResults -> Option NativeArmResults
armResultsFor engine (Some (arms@(NativeArmResults backend _ _ _ _)))
  | probeBackendOf engine == Some backend = Some arms
armResultsFor _ _ = None

-- The native property runner a caller's property phase reaches with its final
-- requests: the target and its source, the plan modules, the requests.  The
-- caller passes the target and source it holds; the merged probe's own leaf
-- ignores them because it closed over the same pair when it was made.
export type NativePropLeaf = String -> String -> List PlanModule -> List PropRequest -> <IO> List PropResult

-- One arm of the file.  A test arm numbers its tests from its first index, so
-- the ordinary tests and each pinned test bind distinct names in one program.
data Arm =
  | DocArm DoctestBatch
  | TestArm Int (List (String, Int, Expr))
  | PropArm NativePropPlan (List PlanModule)

data ArmOut =
  | DocOut RunResult
  | TestOut (List ExResult)
  | PropOut (List PropResult)

-- `docArm` is the examples with their bindings, when the doctest phase runs; `testArm` the ordinary tests and the tests pinned as an expected native
-- error, when the `test "…"` phase runs.  `props` runs the caller's native
-- property phase on the leaf it is given: the property plan is decided there,
-- so the build happens when the leaf is reached with work to run, and after the
-- phase when it is not.
export
runMergedNativeArms : ProbeBackend ->
  String ->
  String ->
  List Decl ->
  Option DoctestBatch ->
  Option (List (String, Int, Expr), List (String, Int, Expr)) ->
  (NativePropLeaf -> <IO> List PropResult) ->
  <IO> NativeArmResults
runMergedNativeArms backend target tsrc userDecls docArm testArm props =
  let fixed = docArms docArm ++ testArms testArm
  let held = Ref None
  let propRows = props (mergedPropLeaf backend held target tsrc userDecls fixed)
  let outs = match !held
    Some ran => ran
    None => runArms backend target tsrc userDecls fixed
  let (ordinary, pinned) = match testOuts outs
    [] => ([], [])
    batch :: each => (batch, each)
  NativeArmResults backend (doctestOut outs) propRows ordinary pinned

-- The property leaf the caller's phase reaches with its final requests.  The
-- phase reaches it at most once per file; a second call runs on its own probe.
mergedPropLeaf : ProbeBackend ->
  Ref (Option (List ArmOut)) ->
  String ->
  String ->
  List Decl ->
  List Arm ->
  String ->
  String ->
  List PlanModule ->
  List PropRequest ->
  <IO> List PropResult
mergedPropLeaf backend held target tsrc userDecls fixed _ _ modules requests =
  match !held
    Some _ => runNativePlannedPropRequests backend target tsrc modules requests
    None =>
      let plan = planNativePropRequests backend target tsrc modules requests
      match nativePropsSettled plan
        Some rows => rows
        None =>
          let outs =
            runArms
              backend
              target
              tsrc
              userDecls
              (fixed ++ [PropArm plan modules])
          held := Some outs
          propOut outs

docArms : Option DoctestBatch -> List Arm
docArms None = []
docArms (Some batch) = [DocArm batch]

testArms : Option (List (String, Int, Expr), List (String, Int, Expr)) ->
  List Arm
testArms None = []
testArms (Some (ordinary, pinned)) =
  TestArm 0 ordinary :: pinnedArms (listLen ordinary + 1) pinned

-- An arm takes one number for each of its tests and one for the runner that
-- ends its section, so no two arms bind the same runner.
pinnedArms : Int -> List (String, Int, Expr) -> List Arm
pinnedArms _ [] = []
pinnedArms i (t :: rest) = TestArm i [t] :: pinnedArms (i + 2) rest

-- A single arm gains nothing from merging, so it runs on its own probe.
runArms : ProbeBackend ->
  String ->
  String ->
  List Decl ->
  List Arm ->
  <IO> List ArmOut
runArms backend target tsrc userDecls arms
  | listLen arms < 2 = map (armAlone backend target tsrc userDecls) arms
  | otherwise = match makeTempDir ()
    Err _ => map (armAlone backend target tsrc userDecls) arms
    Ok tmpDir =>
      let nonce = freshProbeNonce (mintNonce ()) mergedPrefixes tsrc
      -- Bound before the teardown so the binary exists while every section
      -- runs.
      let outs = runMerged backend target tsrc userDecls arms tmpDir nonce
      cleanupTempDir tmpDir
      outs

mergedPrefixes : List String
mergedPrefixes =
  doctestProbePrefixes
    ++ testProbePrefixes
    ++ propProbePrefixes
    ++ ["__nps_", "NpEnv_"]

runMerged : ProbeBackend ->
  String ->
  String ->
  List Decl ->
  List Arm ->
  String ->
  String ->
  <IO> List ArmOut
runMerged backend target tsrc userDecls arms tmpDir nonce =
  let sections = map (armSection nonce) arms
  let outPath = joinPath tmpDir "np_probe"
  if buildMerged backend target tsrc nonce sections tmpDir outPath then
    let splice = spliceAfter (mergedHeader nonce sections) tsrc
    runSections
      backend
      (withRegions
        splice
        (armRegions nonce tsrc (declsStart splice) (zip arms sections)))
      target
      tsrc
      userDecls
      nonce
      outPath
      0
      arms
      sections
  else
    map (armAlone backend target tsrc userDecls) arms

buildMerged : ProbeBackend ->
  String ->
  String ->
  String ->
  List Section ->
  String ->
  String ->
  <IO> Bool
buildMerged backend target tsrc nonce sections tmpDir outPath =
  let entryPath = mergedEntryPath tmpDir target
  let probe = ScratchProbe {
    spName = "medaka_native_probe",
    spTarget = target,
    spRuntimeDep = runtimeDependencyName nonce,
    spTmpDir = tmpDir,
    spLinks = probeLinksLibraries backend,
  }
  match scratchProbeManifest probe
    Err _ => False
    Ok manifest => match writeFile (joinPath tmpDir "medaka.toml") manifest
      Err _ => False
      Ok _ => match writeFile entryPath (mergedSource nonce tsrc sections)
        Err _ => False
        Ok _ =>
          -- The same build every per-arm probe makes, boStrictEmit included
          -- (#2679).
          let paths = probeBuildPaths entryPath outPath
          let options = { probeBuildOptions |
            boExtraRoots =
              targetEntryRoots (joinPath paths.bpRoot "stdlib") target,
            boRealTarget = Some target,
          }
          match buildProbe backend paths tmpDir options
            Err _ => False
            Ok _ => True

-- `np_<basename>`, so the copy cannot claim the original's module id.
mergedEntryPath : String -> String -> String
mergedEntryPath tmpDir target = joinPath tmpDir ("np_" ++ baseOf target)

-- The imports of every section, each once; the target's source once, its own
-- `main` renamed; every section's bindings; one entry per section; and a `main`
-- that runs the section the selector names.  With no selector it runs nothing.
mergedSource : String -> String -> List Section -> String
mergedSource nonce tsrc sections =
  joinNl
    (withTarget (mergedHeader nonce sections) tsrc
      ++ flatMap sectionDecls sections
      ++ entryLines nonce 0 sections
      ++ ["main = match \{envAlias nonce}.getOr \"\{selectorVar nonce}\" \"\""]
      ++ dispatchLines nonce 0 sections
      ++ ["  _ => ()", ""])

-- The probe's own imports and those of every section, each once.
mergedHeader : String -> List Section -> List String
mergedHeader nonce sections =
  distinctLines
    ([
        "import \{runtimeShimModule nonce} as \{runtimeAlias nonce}",
        "import \{envShimModule nonce} as \{envAlias nonce}",
      ]
      ++ flatMap sectionImports sections)
    omEmpty

sectionImports : Section -> List String
sectionImports section = section.secImports

sectionDecls : Section -> List String
sectionDecls section = section.secDecls ++ [""]

-- The regions of the merged probe that reprint a test, a property or an example,
-- the sections' declarations starting on probe line [start] in the order
-- `mergedSource` writes them, [tsrc] the target's source.
armRegions : String -> String -> Int -> List (Arm, Section) -> List Region
armRegions nonce tsrc = go
  where
    go _ [] = []
    go start ((arm, section) :: rest) =
      let here = match arm
        TestArm first tests => testRegions nonce first tests start
        PropArm plan _ =>
          propRegions nonce tsrc plan (sectionDecls section) start
        DocArm batch => doctestRegions nonce batch.examples batch.bindings start
      here ++ go (start + linesIn (sectionDecls section)) rest

distinctLines : List String -> OrdMap Unit -> List String
distinctLines [] _ = []
distinctLines (l :: rest) seen
  | l == "" || omHasKey l seen = distinctLines rest seen
  | otherwise = l :: distinctLines rest (omInsert l () seen)

entryLines : String -> Int -> List Section -> List String
entryLines _ _ [] = []
entryLines nonce k (section :: rest) =
  ["\{entryName nonce k} _ ="]
    ++ section.secEntry
    ++ [""]
    ++ entryLines nonce (k + 1) rest

dispatchLines : String -> Int -> List Section -> List String
dispatchLines _ _ [] = []
dispatchLines nonce k (_ :: rest) =
  "  \"\{sectionKey k}\" => \{entryName nonce k} ()"
    :: dispatchLines nonce (k + 1) rest

entryName : String -> Int -> String
entryName nonce k = "__nps_\{probeNameNonce nonce}_\{intToString k}__"

sectionKey : Int -> String
sectionKey k = "section_\{intToString k}"

selectorVar : String -> String
selectorVar nonce = "MEDAKA_NATIVE_PROBE_SECTION_\{probeNameNonce nonce}"

runSections : ProbeBackend ->
  Splice ->
  String ->
  String ->
  List Decl ->
  String ->
  String ->
  Int ->
  List Arm ->
  List Section ->
  <IO> List ArmOut
-- Bound: a where-local go would take 10 parameters and captures, past the lambda-lift cap of six, and an unlifted list builder loses the constant-stack loop.
-- lint-disable-next-line rule-threaded-invariant
runSections backend splice target tsrc userDecls nonce outPath k (arm :: arms) (section :: sections) =
  let out =
    runSection
      backend
      splice
      target
      tsrc
      userDecls
      nonce
      outPath
      k
      arm
      section.secPrefix
  out
    :: runSections
      backend
      splice
      target
      tsrc
      userDecls
      nonce
      outPath
      (k + 1)
      arms
      sections
runSections _ _ _ _ _ _ _ _ _ _ = []

-- The probe gets the environment every per-arm probe gets, plus the selector.
-- Only the root, `medaka` and the probe's path are read from the build paths.
runSection : ProbeBackend ->
  Splice ->
  String ->
  String ->
  List Decl ->
  String ->
  String ->
  Int ->
  Arm ->
  String ->
  <IO> ArmOut
runSection backend splice target tsrc userDecls nonce outPath k arm prefix =
  let paths = probeBuildPaths target outPath
  let probePath = mergedEntryPath (dirOf outPath) target
  let run arguments =
    map
      ((code, out, errOut) =>
        (code, out, probeNamed probePath splice target errOut))
      (runProbeWith
        backend
        paths
        ["\{selectorVar nonce}=\{sectionKey k}"]
        arguments)
  match run []
    Ok (ran@(_, out, _)) =>
      if anyList (startsWith prefix) (splitNl out) then
        armDecode backend nonce arm ran run
      else
        armAlone backend target tsrc userDecls arm
    Err _ => armAlone backend target tsrc userDecls arm

armSection : String -> Arm -> Section
armSection nonce (DocArm batch) =
  doctestSection nonce batch.examples batch.bindings
armSection nonce (TestArm first tests) = testSection nonce first tests
armSection nonce (PropArm plan modules) = propSection nonce modules plan

-- One arm's results from the run [ran]; a test arm may run the probe again,
-- through [rerun] with program arguments, from the test after one that ended
-- the run.
armDecode : ProbeBackend ->
  String ->
  Arm ->
  (Int, String, String) ->
  (List String -> <IO> Result String (Int, String, String)) ->
  <IO> ArmOut
armDecode backend nonce (DocArm batch) (code, out, errOut) _ =
  let DoctestBatch { examples, bindings } = batch
  let rendered = doctestRendered backend nonce examples bindings code out errOut
  DocOut (buildDetailsFrom rendered batch)
armDecode backend nonce (TestArm first tests) ran rerun =
  TestOut (testResultsResumed backend nonce first tests ran rerun)
armDecode backend nonce (PropArm plan _) (code, out, errOut) _ =
  PropOut (propResultsFromRun backend nonce plan code out errOut)

-- The arm on its own probe, exactly as its engine runs it outside a merge.
armAlone : ProbeBackend -> String -> String -> List Decl -> Arm -> <IO> ArmOut
armAlone backend target tsrc userDecls (DocArm batch) =
  DocOut (runNativeDoctests backend target tsrc userDecls batch)
armAlone backend target tsrc _ (TestArm _ tests) =
  TestOut (runNativeTests backend target tsrc tests)
armAlone backend target tsrc _ (PropArm plan modules) =
  PropOut (runNativePropPlan backend target tsrc modules plan)

-- Every arm output `pick` accepts, in arm order.
armOuts : (ArmOut -> Option a) -> List ArmOut -> List a
armOuts _ [] = []
armOuts pick (out :: rest) = match pick out
  Some x => x :: armOuts pick rest
  None => armOuts pick rest

doctestOut : List ArmOut -> RunResult
doctestOut outs = match armOuts docResult outs
  result :: _ => result
  [] => RunResult 0 0 0 0 []

docResult : ArmOut -> Option RunResult
docResult (DocOut result) = Some result
docResult _ = None

testOuts : List ArmOut -> List (List ExResult)
testOuts outs = armOuts testResult outs

testResult : ArmOut -> Option (List ExResult)
testResult (TestOut results) = Some results
testResult _ = None

propOut : List ArmOut -> List PropResult
propOut outs = match armOuts propResult outs
  rows :: _ => rows
  [] => []

propResult : ArmOut -> Option (List PropResult)
propResult (PropOut rows) = Some rows
propResult _ = None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Expr" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "makeTempDir" false) (mem "ScratchProbe" true) (mem "scratchProbeManifest" false) (mem "cleanupTempDir" false) (mem "probeBuildPaths" false) (mem "BuildOptions" true) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false) (mem "baseOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "joinNl" false) (mem "splitNl" false) (mem "startsWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "buildProbe" false) (mem "probeBackendOf" false) (mem "probeLinksLibraries" false) (mem "probeNamed" false) (mem "runProbeWith" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Region" false) (mem "Section" true) (mem "Splice" false) (mem "declsStart" false) (mem "linesIn" false) (mem "freshProbeNonce" false) (mem "mintNonce" false) (mem "probeNameNonce" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeShimModule" false) (mem "envAlias" false) (mem "envShimModule" false) (mem "spliceAfter" false) (mem "withRegions" false) (mem "withTarget" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "DoctestBatch" true) (mem "Engine" false) (mem "ExResult" false) (mem "RunResult" true) (mem "buildDetailsFrom" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "doctestProbePrefixes" false) (mem "doctestRendered" false) (mem "doctestRegions" false) (mem "doctestSection" false) (mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "runNativeTests" false) (mem "testProbePrefixes" false) (mem "testRegions" false) (mem "testResultsResumed" false) (mem "testSection" false))))
(DUse false (UseGroup ("tools" "native_props") ((mem "NativePropPlan" false) (mem "nativePropsSettled" false) (mem "planNativePropRequests" false) (mem "propProbePrefixes" false) (mem "propRegions" false) (mem "propResultsFromRun" false) (mem "propSection" false) (mem "runNativePlannedPropRequests" false) (mem "runNativePropPlan" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanModule" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "PropResult" false) (mem "PropRequest" false))))
(DData Public "NativeArmResults" () ((variant "NativeArmResults" (ConPos (TyCon "ProbeBackend") (TyCon "RunResult") (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyCon "ExResult")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult")))))) ())
(DTypeSig true "armResultsFor" (TyFun (TyCon "Engine") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))
(DFunDef false "armResultsFor" ((PVar "engine") (PCon "Some" (PAs "arms" (PCon "NativeArmResults" (PVar "backend") PWild PWild PWild PWild)))) (EIf (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "engine")) (EApp (EVar "Some") (EVar "backend"))) (EApp (EVar "Some") (EVar "arms")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "armResultsFor" (PWild PWild) (EVar "None"))
(DTypeAlias true "NativePropLeaf" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))
(DData Private "Arm" () ((variant "DocArm" (ConPos (TyCon "DoctestBatch"))) (variant "TestArm" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))) (variant "PropArm" (ConPos (TyCon "NativePropPlan") (TyApp (TyCon "List") (TyCon "PlanModule"))))) ())
(DData Private "ArmOut" () ((variant "DocOut" (ConPos (TyCon "RunResult"))) (variant "TestOut" (ConPos (TyApp (TyCon "List") (TyCon "ExResult")))) (variant "PropOut" (ConPos (TyApp (TyCon "List") (TyCon "PropResult"))))) ())
(DTypeSig true "runMergedNativeArms" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "DoctestBatch")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))) (TyFun (TyFun (TyCon "NativePropLeaf") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))) (TyEffect ("IO") None (TyCon "NativeArmResults"))))))))))
(DFunDef false "runMergedNativeArms" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "docArm") (PVar "testArm") (PVar "props")) (EBlock (DoLet false false (PVar "fixed") (EBinOp "++" (EApp (EVar "docArms") (EVar "docArm")) (EApp (EVar "testArms") (EVar "testArm")))) (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "propRows") (EApp (EVar "props") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergedPropLeaf") (EVar "backend")) (EVar "held")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "fixed")))) (DoLet false false (PVar "outs") (EMatch (EUnOp "!" (EVar "held")) (arm (PCon "Some" (PVar "ran")) () (EVar "ran")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runArms") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "fixed"))))) (DoLet false false (PTuple (PVar "ordinary") (PVar "pinned")) (EMatch (EApp (EVar "testOuts") (EVar "outs")) (arm (PList) () (ETuple (EListLit) (EListLit))) (arm (PCons (PVar "batch") (PVar "each")) () (ETuple (EVar "batch") (EVar "each"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "NativeArmResults") (EVar "backend")) (EApp (EVar "doctestOut") (EVar "outs"))) (EVar "propRows")) (EVar "ordinary")) (EVar "pinned")))))
(DTypeSig false "mergedPropLeaf" (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ArmOut")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))
(DFunDef false "mergedPropLeaf" ((PVar "backend") (PVar "held") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "fixed") PWild PWild (PVar "modules") (PVar "requests")) (EMatch (EUnOp "!" (EVar "held")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runNativePlannedPropRequests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "modules")) (EVar "requests"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "plan") (EApp (EApp (EApp (EApp (EApp (EVar "planNativePropRequests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "modules")) (EVar "requests"))) (DoExpr (EMatch (EApp (EVar "nativePropsSettled") (EVar "plan")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EApp (EApp (EApp (EVar "runArms") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EBinOp "++" (EVar "fixed") (EListLit (EApp (EApp (EVar "PropArm") (EVar "plan")) (EVar "modules")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "held")) (EApp (EVar "Some") (EVar "outs")))) (DoExpr (EApp (EVar "propOut") (EVar "outs")))))))))))
(DTypeSig false "docArms" (TyFun (TyApp (TyCon "Option") (TyCon "DoctestBatch")) (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "docArms" ((PCon "None")) (EListLit))
(DFunDef false "docArms" ((PCon "Some" (PVar "batch"))) (EListLit (EApp (EVar "DocArm") (EVar "batch"))))
(DTypeSig false "testArms" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))) (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "testArms" ((PCon "None")) (EListLit))
(DFunDef false "testArms" ((PCon "Some" (PTuple (PVar "ordinary") (PVar "pinned")))) (EBinOp "::" (EApp (EApp (EVar "TestArm") (ELit (LInt 0))) (EVar "ordinary")) (EApp (EApp (EVar "pinnedArms") (EBinOp "+" (EApp (EVar "listLen") (EVar "ordinary")) (ELit (LInt 1)))) (EVar "pinned"))))
(DTypeSig false "pinnedArms" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "pinnedArms" (PWild (PList)) (EListLit))
(DFunDef false "pinnedArms" ((PVar "i") (PCons (PVar "t") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "TestArm") (EVar "i")) (EListLit (EVar "t"))) (EApp (EApp (EVar "pinnedArms") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "rest"))))
(DTypeSig false "runArms" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ArmOut")))))))))
(DFunDef false "runArms" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "arms")) (EIf (EBinOp "<" (EApp (EVar "listLen") (EVar "arms")) (ELit (LInt 2))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls"))) (EVar "arms")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls"))) (EVar "arms"))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "mergedPrefixes")) (EVar "tsrc"))) (DoLet false false (PVar "outs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runMerged") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "arms")) (EVar "tmpDir")) (EVar "nonce"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "outs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergedPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "mergedPrefixes" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "doctestProbePrefixes") (EVar "testProbePrefixes")) (EVar "propProbePrefixes")) (EListLit (ELit (LString "__nps_")) (ELit (LString "NpEnv_")))))
(DTypeSig false "runMerged" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ArmOut")))))))))))
(DFunDef false "runMerged" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "arms") (PVar "tmpDir") (PVar "nonce")) (EBlock (DoLet false false (PVar "sections") (EApp (EApp (EVar "map") (EApp (EVar "armSection") (EVar "nonce"))) (EVar "arms"))) (DoLet false false (PVar "outPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "np_probe")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildMerged") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "nonce")) (EVar "sections")) (EVar "tmpDir")) (EVar "outPath")) (EBlock (DoLet false false (PVar "splice") (EApp (EApp (EVar "spliceAfter") (EApp (EApp (EVar "mergedHeader") (EVar "nonce")) (EVar "sections"))) (EVar "tsrc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSections") (EVar "backend")) (EApp (EApp (EVar "withRegions") (EVar "splice")) (EApp (EApp (EApp (EApp (EVar "armRegions") (EVar "nonce")) (EVar "tsrc")) (EApp (EVar "declsStart") (EVar "splice"))) (EApp (EApp (EVar "zip") (EVar "arms")) (EVar "sections"))))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "nonce")) (EVar "outPath")) (ELit (LInt 0))) (EVar "arms")) (EVar "sections")))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls"))) (EVar "arms"))))))
(DTypeSig false "buildMerged" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))))))
(DFunDef false "buildMerged" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "nonce") (PVar "sections") (PVar "tmpDir") (PVar "outPath")) (EBlock (DoLet false false (PVar "entryPath") (EApp (EApp (EVar "mergedEntryPath") (EVar "tmpDir")) (EVar "target"))) (DoLet false false (PVar "probe") (ERecordCreate "ScratchProbe" ((fa "spName" (ELit (LString "medaka_native_probe"))) (fa "spTarget" (EVar "target")) (fa "spRuntimeDep" (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (fa "spTmpDir" (EVar "tmpDir")) (fa "spLinks" (EApp (EVar "probeLinksLibraries") (EVar "backend")))))) (DoExpr (EMatch (EApp (EVar "scratchProbeManifest") (EVar "probe")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "manifest")) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "medaka.toml")))) (EVar "manifest")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "entryPath")) (EApp (EApp (EApp (EVar "mergedSource") (EVar "nonce")) (EVar "tsrc")) (EVar "sections"))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "entryPath")) (EVar "outPath"))) (DoLet false false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EApp (EApp (EVar "targetEntryRoots") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib")))) (EVar "target"))) (fa "boRealTarget" (EApp (EVar "Some") (EVar "target")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "backend")) (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EVar "True"))))))))))))))
(DTypeSig false "mergedEntryPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "mergedEntryPath" ((PVar "tmpDir") (PVar "target")) (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EBinOp "++" (ELit (LString "np_")) (EApp (EVar "baseOf") (EVar "target")))))
(DTypeSig false "mergedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyCon "String")))))
(DFunDef false "mergedSource" ((PVar "nonce") (PVar "tsrc") (PVar "sections")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "withTarget") (EApp (EApp (EVar "mergedHeader") (EVar "nonce")) (EVar "sections"))) (EVar "tsrc")) (EApp (EApp (EVar "flatMap") (EVar "sectionDecls")) (EVar "sections"))) (EApp (EApp (EApp (EVar "entryLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "sections"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "main = match ")) (EApp (EVar "$core.display") (EApp (EVar "envAlias") (EVar "nonce")))) (ELit (LString ".getOr \""))) (EApp (EVar "$core.display") (EApp (EVar "selectorVar") (EVar "nonce")))) (ELit (LString "\" \"\""))))) (EApp (EApp (EApp (EVar "dispatchLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "sections"))) (EListLit (ELit (LString "  _ => ()")) (ELit (LString ""))))))
(DTypeSig false "mergedHeader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mergedHeader" ((PVar "nonce") (PVar "sections")) (EApp (EApp (EVar "distinctLines") (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "envShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "envAlias") (EVar "nonce")))) (ELit (LString "")))) (EApp (EApp (EVar "flatMap") (EVar "sectionImports")) (EVar "sections")))) (EVar "omEmpty")))
(DTypeSig false "sectionImports" (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sectionImports" ((PVar "section")) (EFieldAccess (EVar "section") "secImports"))
(DTypeSig false "sectionDecls" (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sectionDecls" ((PVar "section")) (EBinOp "++" (EFieldAccess (EVar "section") "secDecls") (EListLit (ELit (LString "")))))
(DTypeSig false "armRegions" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Arm") (TyCon "Section"))) (TyApp (TyCon "List") (TyCon "Region")))))))
(DFunDef false "armRegions" ((PVar "nonce") (PVar "tsrc")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "start") (PCons (PTuple (PVar "arm") (PVar "section")) (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "arm") (arm (PCon "TestArm" (PVar "first") (PVar "tests")) () (EApp (EApp (EApp (EApp (EVar "testRegions") (EVar "nonce")) (EVar "first")) (EVar "tests")) (EVar "start"))) (arm (PCon "PropArm" (PVar "plan") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "propRegions") (EVar "nonce")) (EVar "tsrc")) (EVar "plan")) (EApp (EVar "sectionDecls") (EVar "section"))) (EVar "start"))) (arm (PCon "DocArm" (PVar "batch")) () (EApp (EApp (EApp (EApp (EVar "doctestRegions") (EVar "nonce")) (EFieldAccess (EVar "batch") "examples")) (EFieldAccess (EVar "batch") "bindings")) (EVar "start"))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "start") (EApp (EVar "linesIn") (EApp (EVar "sectionDecls") (EVar "section"))))) (EVar "rest")))))))) (EVar "go")))
(DTypeSig false "distinctLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctLines" ((PList) PWild) (EListLit))
(DFunDef false "distinctLines" ((PCons (PVar "l") (PVar "rest")) (PVar "seen")) (EIf (EBinOp "||" (EBinOp "==" (EVar "l") (ELit (LString ""))) (EApp (EApp (EVar "omHasKey") (EVar "l")) (EVar "seen"))) (EApp (EApp (EVar "distinctLines") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EApp (EVar "distinctLines") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "l")) (ELit LUnit)) (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "entryLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "entryLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "entryLines" ((PVar "nonce") (PVar "k") (PCons (PVar "section") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "entryName") (EVar "nonce")) (EVar "k")))) (ELit (LString " _ =")))) (EFieldAccess (EVar "section") "secEntry")) (EListLit (ELit (LString "")))) (EApp (EApp (EApp (EVar "entryLines") (EVar "nonce")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "dispatchLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dispatchLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "dispatchLines" ((PVar "nonce") (PVar "k") (PCons PWild (PVar "rest"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  \"")) (EApp (EVar "$core.display") (EApp (EVar "sectionKey") (EVar "k")))) (ELit (LString "\" => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "entryName") (EVar "nonce")) (EVar "k")))) (ELit (LString " ()"))) (EApp (EApp (EApp (EVar "dispatchLines") (EVar "nonce")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "entryName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "entryName" ((PVar "nonce") (PVar "k")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__nps_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "__"))))
(DTypeSig false "sectionKey" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "sectionKey" ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "section_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))
(DTypeSig false "selectorVar" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "selectorVar" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_NATIVE_PROBE_SECTION_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig false "runSections" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ArmOut"))))))))))))))
(DFunDef false "runSections" ((PVar "backend") (PVar "splice") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "nonce") (PVar "outPath") (PVar "k") (PCons (PVar "arm") (PVar "arms")) (PCons (PVar "section") (PVar "sections"))) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSection") (EVar "backend")) (EVar "splice")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "nonce")) (EVar "outPath")) (EVar "k")) (EVar "arm")) (EFieldAccess (EVar "section") "secPrefix"))) (DoExpr (EBinOp "::" (EVar "out") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSections") (EVar "backend")) (EVar "splice")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "nonce")) (EVar "outPath")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "arms")) (EVar "sections"))))))
(DFunDef false "runSections" (PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DTypeSig false "runSection" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Arm") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ArmOut")))))))))))))
(DFunDef false "runSection" ((PVar "backend") (PVar "splice") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "nonce") (PVar "outPath") (PVar "k") (PVar "arm") (PVar "prefix")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "target")) (EVar "outPath"))) (DoLet false false (PVar "probePath") (EApp (EApp (EVar "mergedEntryPath") (EApp (EVar "dirOf") (EVar "outPath"))) (EVar "target"))) (DoLet false true (PVar "run") (ELam ((PVar "arguments")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "code") (PVar "out") (PVar "errOut"))) (ETuple (EVar "code") (EVar "out") (EApp (EApp (EApp (EApp (EVar "probeNamed") (EVar "probePath")) (EVar "splice")) (EVar "target")) (EVar "errOut"))))) (EApp (EApp (EApp (EApp (EVar "runProbeWith") (EVar "backend")) (EVar "paths")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "selectorVar") (EVar "nonce")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "sectionKey") (EVar "k")))) (ELit (LString ""))))) (EVar "arguments"))))) (DoExpr (EMatch (EApp (EVar "run") (EListLit)) (arm (PCon "Ok" (PAs "ran" (PTuple PWild (PVar "out") PWild))) () (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EVar "prefix"))) (EApp (EVar "splitNl") (EVar "out"))) (EApp (EApp (EApp (EApp (EApp (EVar "armDecode") (EVar "backend")) (EVar "nonce")) (EVar "arm")) (EVar "ran")) (EVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "arm")))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "arm")))))))
(DTypeSig false "armSection" (TyFun (TyCon "String") (TyFun (TyCon "Arm") (TyCon "Section"))))
(DFunDef false "armSection" ((PVar "nonce") (PCon "DocArm" (PVar "batch"))) (EApp (EApp (EApp (EVar "doctestSection") (EVar "nonce")) (EFieldAccess (EVar "batch") "examples")) (EFieldAccess (EVar "batch") "bindings")))
(DFunDef false "armSection" ((PVar "nonce") (PCon "TestArm" (PVar "first") (PVar "tests"))) (EApp (EApp (EApp (EVar "testSection") (EVar "nonce")) (EVar "first")) (EVar "tests")))
(DFunDef false "armSection" ((PVar "nonce") (PCon "PropArm" (PVar "plan") (PVar "modules"))) (EApp (EApp (EApp (EVar "propSection") (EVar "nonce")) (EVar "modules")) (EVar "plan")))
(DTypeSig false "armDecode" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "Arm") (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))) (TyEffect ("IO") None (TyCon "ArmOut"))))))))
(DFunDef false "armDecode" ((PVar "backend") (PVar "nonce") (PCon "DocArm" (PVar "batch")) (PTuple (PVar "code") (PVar "out") (PVar "errOut")) PWild) (EBlock (DoLet false false (PRec "DoctestBatch" ((rf "examples" None) (rf "bindings" None)) false) (EVar "batch")) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestRendered") (EVar "backend")) (EVar "nonce")) (EVar "examples")) (EVar "bindings")) (EVar "code")) (EVar "out")) (EVar "errOut"))) (DoExpr (EApp (EVar "DocOut") (EApp (EApp (EVar "buildDetailsFrom") (EVar "rendered")) (EVar "batch"))))))
(DFunDef false "armDecode" ((PVar "backend") (PVar "nonce") (PCon "TestArm" (PVar "first") (PVar "tests")) (PVar "ran") (PVar "rerun")) (EApp (EVar "TestOut") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testResultsResumed") (EVar "backend")) (EVar "nonce")) (EVar "first")) (EVar "tests")) (EVar "ran")) (EVar "rerun"))))
(DFunDef false "armDecode" ((PVar "backend") (PVar "nonce") (PCon "PropArm" (PVar "plan") PWild) (PTuple (PVar "code") (PVar "out") (PVar "errOut")) PWild) (EApp (EVar "PropOut") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propResultsFromRun") (EVar "backend")) (EVar "nonce")) (EVar "plan")) (EVar "code")) (EVar "out")) (EVar "errOut"))))
(DTypeSig false "armAlone" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Arm") (TyEffect ("IO") None (TyCon "ArmOut"))))))))
(DFunDef false "armAlone" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PCon "DocArm" (PVar "batch"))) (EApp (EVar "DocOut") (EApp (EApp (EApp (EApp (EApp (EVar "runNativeDoctests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "batch"))))
(DFunDef false "armAlone" ((PVar "backend") (PVar "target") (PVar "tsrc") PWild (PCon "TestArm" PWild (PVar "tests"))) (EApp (EVar "TestOut") (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "tests"))))
(DFunDef false "armAlone" ((PVar "backend") (PVar "target") (PVar "tsrc") PWild (PCon "PropArm" (PVar "plan") (PVar "modules"))) (EApp (EVar "PropOut") (EApp (EApp (EApp (EApp (EApp (EVar "runNativePropPlan") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "modules")) (EVar "plan"))))
(DTypeSig false "armOuts" (TyFun (TyFun (TyCon "ArmOut") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyCon "ArmOut")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "armOuts" (PWild (PList)) (EListLit))
(DFunDef false "armOuts" ((PVar "pick") (PCons (PVar "out") (PVar "rest"))) (EMatch (EApp (EVar "pick") (EVar "out")) (arm (PCon "Some" (PVar "x")) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "armOuts") (EVar "pick")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "armOuts") (EVar "pick")) (EVar "rest")))))
(DTypeSig false "doctestOut" (TyFun (TyApp (TyCon "List") (TyCon "ArmOut")) (TyCon "RunResult")))
(DFunDef false "doctestOut" ((PVar "outs")) (EMatch (EApp (EApp (EVar "armOuts") (EVar "docResult")) (EVar "outs")) (arm (PCons (PVar "result") PWild) () (EVar "result")) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))))
(DTypeSig false "docResult" (TyFun (TyCon "ArmOut") (TyApp (TyCon "Option") (TyCon "RunResult"))))
(DFunDef false "docResult" ((PCon "DocOut" (PVar "result"))) (EApp (EVar "Some") (EVar "result")))
(DFunDef false "docResult" (PWild) (EVar "None"))
(DTypeSig false "testOuts" (TyFun (TyApp (TyCon "List") (TyCon "ArmOut")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult")))))
(DFunDef false "testOuts" ((PVar "outs")) (EApp (EApp (EVar "armOuts") (EVar "testResult")) (EVar "outs")))
(DTypeSig false "testResult" (TyFun (TyCon "ArmOut") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ExResult")))))
(DFunDef false "testResult" ((PCon "TestOut" (PVar "results"))) (EApp (EVar "Some") (EVar "results")))
(DFunDef false "testResult" (PWild) (EVar "None"))
(DTypeSig false "propOut" (TyFun (TyApp (TyCon "List") (TyCon "ArmOut")) (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "propOut" ((PVar "outs")) (EMatch (EApp (EApp (EVar "armOuts") (EVar "propResult")) (EVar "outs")) (arm (PCons (PVar "rows") PWild) () (EVar "rows")) (arm (PList) () (EListLit))))
(DTypeSig false "propResult" (TyFun (TyCon "ArmOut") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PropResult")))))
(DFunDef false "propResult" ((PCon "PropOut" (PVar "rows"))) (EApp (EVar "Some") (EVar "rows")))
(DFunDef false "propResult" (PWild) (EVar "None"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Expr" false))))
(DUse false (UseGroup ("driver" "build_cmd") ((mem "makeTempDir" false) (mem "ScratchProbe" true) (mem "scratchProbeManifest" false) (mem "cleanupTempDir" false) (mem "probeBuildPaths" false) (mem "BuildOptions" true) (mem "probeBuildOptions" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "targetEntryRoots" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false) (mem "baseOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "joinNl" false) (mem "splitNl" false) (mem "startsWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "ProbeBackend" false) (mem "buildProbe" false) (mem "probeBackendOf" false) (mem "probeLinksLibraries" false) (mem "probeNamed" false) (mem "runProbeWith" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "Region" false) (mem "Section" true) (mem "Splice" false) (mem "declsStart" false) (mem "linesIn" false) (mem "freshProbeNonce" false) (mem "mintNonce" false) (mem "probeNameNonce" false) (mem "runtimeAlias" false) (mem "runtimeDependencyName" false) (mem "runtimeShimModule" false) (mem "envAlias" false) (mem "envShimModule" false) (mem "spliceAfter" false) (mem "withRegions" false) (mem "withTarget" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "DoctestBatch" true) (mem "Engine" false) (mem "ExResult" false) (mem "RunResult" true) (mem "buildDetailsFrom" false))))
(DUse false (UseGroup ("tools" "native_doctest") ((mem "doctestProbePrefixes" false) (mem "doctestRendered" false) (mem "doctestRegions" false) (mem "doctestSection" false) (mem "runNativeDoctests" false))))
(DUse false (UseGroup ("tools" "native_test_decls") ((mem "runNativeTests" false) (mem "testProbePrefixes" false) (mem "testRegions" false) (mem "testResultsResumed" false) (mem "testSection" false))))
(DUse false (UseGroup ("tools" "native_props") ((mem "NativePropPlan" false) (mem "nativePropsSettled" false) (mem "planNativePropRequests" false) (mem "propProbePrefixes" false) (mem "propRegions" false) (mem "propResultsFromRun" false) (mem "propSection" false) (mem "runNativePlannedPropRequests" false) (mem "runNativePropPlan" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanModule" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "PropResult" false) (mem "PropRequest" false))))
(DData Public "NativeArmResults" () ((variant "NativeArmResults" (ConPos (TyCon "ProbeBackend") (TyCon "RunResult") (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyCon "ExResult")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult")))))) ())
(DTypeSig true "armResultsFor" (TyFun (TyCon "Engine") (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyApp (TyCon "Option") (TyCon "NativeArmResults")))))
(DFunDef false "armResultsFor" ((PVar "engine") (PCon "Some" (PAs "arms" (PCon "NativeArmResults" (PVar "backend") PWild PWild PWild PWild)))) (EIf (EBinOp "==" (EApp (EVar "probeBackendOf") (EVar "engine")) (EApp (EVar "Some") (EVar "backend"))) (EApp (EVar "Some") (EVar "arms")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "armResultsFor" (PWild PWild) (EVar "None"))
(DTypeAlias true "NativePropLeaf" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))
(DData Private "Arm" () ((variant "DocArm" (ConPos (TyCon "DoctestBatch"))) (variant "TestArm" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))) (variant "PropArm" (ConPos (TyCon "NativePropPlan") (TyApp (TyCon "List") (TyCon "PlanModule"))))) ())
(DData Private "ArmOut" () ((variant "DocOut" (ConPos (TyCon "RunResult"))) (variant "TestOut" (ConPos (TyApp (TyCon "List") (TyCon "ExResult")))) (variant "PropOut" (ConPos (TyApp (TyCon "List") (TyCon "PropResult"))))) ())
(DTypeSig true "runMergedNativeArms" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "DoctestBatch")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))) (TyFun (TyFun (TyCon "NativePropLeaf") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))) (TyEffect ("IO") None (TyCon "NativeArmResults"))))))))))
(DFunDef false "runMergedNativeArms" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "docArm") (PVar "testArm") (PVar "props")) (EBlock (DoLet false false (PVar "fixed") (EBinOp "++" (EApp (EVar "docArms") (EVar "docArm")) (EApp (EVar "testArms") (EVar "testArm")))) (DoLet false false (PVar "held") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "propRows") (EApp (EVar "props") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergedPropLeaf") (EVar "backend")) (EVar "held")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "fixed")))) (DoLet false false (PVar "outs") (EMatch (EUnOp "!" (EVar "held")) (arm (PCon "Some" (PVar "ran")) () (EVar "ran")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "runArms") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "fixed"))))) (DoLet false false (PTuple (PVar "ordinary") (PVar "pinned")) (EMatch (EApp (EVar "testOuts") (EVar "outs")) (arm (PList) () (ETuple (EListLit) (EListLit))) (arm (PCons (PVar "batch") (PVar "each")) () (ETuple (EVar "batch") (EDictApp "each"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "NativeArmResults") (EVar "backend")) (EApp (EVar "doctestOut") (EVar "outs"))) (EVar "propRows")) (EVar "ordinary")) (EVar "pinned")))))
(DTypeSig false "mergedPropLeaf" (TyFun (TyCon "ProbeBackend") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ArmOut")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))))))
(DFunDef false "mergedPropLeaf" ((PVar "backend") (PVar "held") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "fixed") PWild PWild (PVar "modules") (PVar "requests")) (EMatch (EUnOp "!" (EVar "held")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "runNativePlannedPropRequests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "modules")) (EVar "requests"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "plan") (EApp (EApp (EApp (EApp (EApp (EVar "planNativePropRequests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "modules")) (EVar "requests"))) (DoExpr (EMatch (EApp (EVar "nativePropsSettled") (EVar "plan")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EApp (EApp (EApp (EVar "runArms") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EBinOp "++" (EVar "fixed") (EListLit (EApp (EApp (EVar "PropArm") (EVar "plan")) (EVar "modules")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "held")) (EApp (EVar "Some") (EVar "outs")))) (DoExpr (EApp (EVar "propOut") (EVar "outs")))))))))))
(DTypeSig false "docArms" (TyFun (TyApp (TyCon "Option") (TyCon "DoctestBatch")) (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "docArms" ((PCon "None")) (EListLit))
(DFunDef false "docArms" ((PCon "Some" (PVar "batch"))) (EListLit (EApp (EVar "DocArm") (EVar "batch"))))
(DTypeSig false "testArms" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))))) (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "testArms" ((PCon "None")) (EListLit))
(DFunDef false "testArms" ((PCon "Some" (PTuple (PVar "ordinary") (PVar "pinned")))) (EBinOp "::" (EApp (EApp (EVar "TestArm") (ELit (LInt 0))) (EVar "ordinary")) (EApp (EApp (EVar "pinnedArms") (EBinOp "+" (EApp (EVar "listLen") (EVar "ordinary")) (ELit (LInt 1)))) (EVar "pinned"))))
(DTypeSig false "pinnedArms" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Arm")))))
(DFunDef false "pinnedArms" (PWild (PList)) (EListLit))
(DFunDef false "pinnedArms" ((PVar "i") (PCons (PVar "t") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "TestArm") (EVar "i")) (EListLit (EVar "t"))) (EApp (EApp (EVar "pinnedArms") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "rest"))))
(DTypeSig false "runArms" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ArmOut")))))))))
(DFunDef false "runArms" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "arms")) (EIf (EBinOp "<" (EApp (EVar "listLen") (EVar "arms")) (ELit (LInt 2))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls"))) (EVar "arms")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" PWild) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls"))) (EVar "arms"))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "nonce") (EApp (EApp (EApp (EVar "freshProbeNonce") (EApp (EVar "mintNonce") (ELit LUnit))) (EVar "mergedPrefixes")) (EVar "tsrc"))) (DoLet false false (PVar "outs") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runMerged") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "arms")) (EVar "tmpDir")) (EVar "nonce"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "outs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergedPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "mergedPrefixes" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "doctestProbePrefixes") (EVar "testProbePrefixes")) (EVar "propProbePrefixes")) (EListLit (ELit (LString "__nps_")) (ELit (LString "NpEnv_")))))
(DTypeSig false "runMerged" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ArmOut")))))))))))
(DFunDef false "runMerged" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "arms") (PVar "tmpDir") (PVar "nonce")) (EBlock (DoLet false false (PVar "sections") (EApp (EApp (EMethodRef "map") (EApp (EVar "armSection") (EVar "nonce"))) (EVar "arms"))) (DoLet false false (PVar "outPath") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "np_probe")))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildMerged") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "nonce")) (EVar "sections")) (EVar "tmpDir")) (EVar "outPath")) (EBlock (DoLet false false (PVar "splice") (EApp (EApp (EVar "spliceAfter") (EApp (EApp (EVar "mergedHeader") (EVar "nonce")) (EVar "sections"))) (EVar "tsrc"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSections") (EVar "backend")) (EApp (EApp (EVar "withRegions") (EVar "splice")) (EApp (EApp (EApp (EApp (EVar "armRegions") (EVar "nonce")) (EVar "tsrc")) (EApp (EVar "declsStart") (EVar "splice"))) (EApp (EApp (EVar "zip") (EVar "arms")) (EVar "sections"))))) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "nonce")) (EVar "outPath")) (ELit (LInt 0))) (EVar "arms")) (EVar "sections")))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls"))) (EVar "arms"))))))
(DTypeSig false "buildMerged" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))))))
(DFunDef false "buildMerged" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "nonce") (PVar "sections") (PVar "tmpDir") (PVar "outPath")) (EBlock (DoLet false false (PVar "entryPath") (EApp (EApp (EVar "mergedEntryPath") (EVar "tmpDir")) (EVar "target"))) (DoLet false false (PVar "probe") (ERecordCreate "ScratchProbe" ((fa "spName" (ELit (LString "medaka_native_probe"))) (fa "spTarget" (EVar "target")) (fa "spRuntimeDep" (EApp (EVar "runtimeDependencyName") (EVar "nonce"))) (fa "spTmpDir" (EVar "tmpDir")) (fa "spLinks" (EApp (EVar "probeLinksLibraries") (EVar "backend")))))) (DoExpr (EMatch (EApp (EVar "scratchProbeManifest") (EVar "probe")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "manifest")) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "medaka.toml")))) (EVar "manifest")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "entryPath")) (EApp (EApp (EApp (EVar "mergedSource") (EVar "nonce")) (EVar "tsrc")) (EVar "sections"))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "entryPath")) (EVar "outPath"))) (DoLet false false (PVar "options") (ERecordUpdate (EVar "probeBuildOptions") ((fa "boExtraRoots" (EApp (EApp (EVar "targetEntryRoots") (EApp (EApp (EVar "joinPath") (EFieldAccess (EVar "paths") "bpRoot")) (ELit (LString "stdlib")))) (EVar "target"))) (fa "boRealTarget" (EApp (EVar "Some") (EVar "target")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "buildProbe") (EVar "backend")) (EVar "paths")) (EVar "tmpDir")) (EVar "options")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" PWild) () (EVar "True"))))))))))))))
(DTypeSig false "mergedEntryPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "mergedEntryPath" ((PVar "tmpDir") (PVar "target")) (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (EBinOp "++" (ELit (LString "np_")) (EApp (EVar "baseOf") (EVar "target")))))
(DTypeSig false "mergedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyCon "String")))))
(DFunDef false "mergedSource" ((PVar "nonce") (PVar "tsrc") (PVar "sections")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "withTarget") (EApp (EApp (EVar "mergedHeader") (EVar "nonce")) (EVar "sections"))) (EVar "tsrc")) (EApp (EApp (EDictApp "flatMap") (EVar "sectionDecls")) (EVar "sections"))) (EApp (EApp (EApp (EVar "entryLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "sections"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "main = match ")) (EApp (EVar "$core.display") (EApp (EVar "envAlias") (EVar "nonce")))) (ELit (LString ".getOr \""))) (EApp (EVar "$core.display") (EApp (EVar "selectorVar") (EVar "nonce")))) (ELit (LString "\" \"\""))))) (EApp (EApp (EApp (EVar "dispatchLines") (EVar "nonce")) (ELit (LInt 0))) (EVar "sections"))) (EListLit (ELit (LString "  _ => ()")) (ELit (LString ""))))))
(DTypeSig false "mergedHeader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mergedHeader" ((PVar "nonce") (PVar "sections")) (EApp (EApp (EVar "distinctLines") (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "runtimeShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "runtimeAlias") (EVar "nonce")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EApp (EVar "envShimModule") (EVar "nonce")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EApp (EVar "envAlias") (EVar "nonce")))) (ELit (LString "")))) (EApp (EApp (EDictApp "flatMap") (EVar "sectionImports")) (EVar "sections")))) (EVar "omEmpty")))
(DTypeSig false "sectionImports" (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sectionImports" ((PVar "section")) (EFieldAccess (EVar "section") "secImports"))
(DTypeSig false "sectionDecls" (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "sectionDecls" ((PVar "section")) (EBinOp "++" (EFieldAccess (EVar "section") "secDecls") (EListLit (ELit (LString "")))))
(DTypeSig false "armRegions" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Arm") (TyCon "Section"))) (TyApp (TyCon "List") (TyCon "Region")))))))
(DFunDef false "armRegions" ((PVar "nonce") (PVar "tsrc")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "start") (PCons (PTuple (PVar "arm") (PVar "section")) (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EVar "arm") (arm (PCon "TestArm" (PVar "first") (PVar "tests")) () (EApp (EApp (EApp (EApp (EVar "testRegions") (EVar "nonce")) (EVar "first")) (EVar "tests")) (EVar "start"))) (arm (PCon "PropArm" (PVar "plan") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "propRegions") (EVar "nonce")) (EVar "tsrc")) (EVar "plan")) (EApp (EVar "sectionDecls") (EVar "section"))) (EVar "start"))) (arm (PCon "DocArm" (PVar "batch")) () (EApp (EApp (EApp (EApp (EVar "doctestRegions") (EVar "nonce")) (EFieldAccess (EVar "batch") "examples")) (EFieldAccess (EVar "batch") "bindings")) (EVar "start"))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "start") (EApp (EVar "linesIn") (EApp (EVar "sectionDecls") (EVar "section"))))) (EVar "rest")))))))) (EVar "go")))
(DTypeSig false "distinctLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctLines" ((PList) PWild) (EListLit))
(DFunDef false "distinctLines" ((PCons (PVar "l") (PVar "rest")) (PVar "seen")) (EIf (EBinOp "||" (EBinOp "==" (EVar "l") (ELit (LString ""))) (EApp (EApp (EVar "omHasKey") (EVar "l")) (EVar "seen"))) (EApp (EApp (EVar "distinctLines") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "l") (EApp (EApp (EVar "distinctLines") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "l")) (ELit LUnit)) (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "entryLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "entryLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "entryLines" ((PVar "nonce") (PVar "k") (PCons (PVar "section") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "entryName") (EVar "nonce")) (EVar "k")))) (ELit (LString " _ =")))) (EFieldAccess (EVar "section") "secEntry")) (EListLit (ELit (LString "")))) (EApp (EApp (EApp (EVar "entryLines") (EVar "nonce")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "dispatchLines" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dispatchLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "dispatchLines" ((PVar "nonce") (PVar "k") (PCons PWild (PVar "rest"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  \"")) (EApp (EVar "$core.display") (EApp (EVar "sectionKey") (EVar "k")))) (ELit (LString "\" => "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "entryName") (EVar "nonce")) (EVar "k")))) (ELit (LString " ()"))) (EApp (EApp (EApp (EVar "dispatchLines") (EVar "nonce")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "entryName" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "entryName" ((PVar "nonce") (PVar "k")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "__nps_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString "_"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "__"))))
(DTypeSig false "sectionKey" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "sectionKey" ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "section_")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString ""))))
(DTypeSig false "selectorVar" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "selectorVar" ((PVar "nonce")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_NATIVE_PROBE_SECTION_")) (EApp (EVar "$core.display") (EApp (EVar "probeNameNonce") (EVar "nonce")))) (ELit (LString ""))))
(DTypeSig false "runSections" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ArmOut"))))))))))))))
(DFunDef false "runSections" ((PVar "backend") (PVar "splice") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "nonce") (PVar "outPath") (PVar "k") (PCons (PVar "arm") (PVar "arms")) (PCons (PVar "section") (PVar "sections"))) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSection") (EVar "backend")) (EVar "splice")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "nonce")) (EVar "outPath")) (EVar "k")) (EVar "arm")) (EFieldAccess (EVar "section") "secPrefix"))) (DoExpr (EBinOp "::" (EVar "out") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runSections") (EVar "backend")) (EVar "splice")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "nonce")) (EVar "outPath")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "arms")) (EVar "sections"))))))
(DFunDef false "runSections" (PWild PWild PWild PWild PWild PWild PWild PWild PWild PWild) (EListLit))
(DTypeSig false "runSection" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "Splice") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Arm") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ArmOut")))))))))))))
(DFunDef false "runSection" ((PVar "backend") (PVar "splice") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PVar "nonce") (PVar "outPath") (PVar "k") (PVar "arm") (PVar "prefix")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "probeBuildPaths") (EVar "target")) (EVar "outPath"))) (DoLet false false (PVar "probePath") (EApp (EApp (EVar "mergedEntryPath") (EApp (EVar "dirOf") (EVar "outPath"))) (EVar "target"))) (DoLet false true (PVar "run") (ELam ((PVar "arguments")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "code") (PVar "out") (PVar "errOut"))) (ETuple (EVar "code") (EVar "out") (EApp (EApp (EApp (EApp (EVar "probeNamed") (EVar "probePath")) (EVar "splice")) (EVar "target")) (EVar "errOut"))))) (EApp (EApp (EApp (EApp (EVar "runProbeWith") (EVar "backend")) (EVar "paths")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "selectorVar") (EVar "nonce")))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "sectionKey") (EVar "k")))) (ELit (LString ""))))) (EVar "arguments"))))) (DoExpr (EMatch (EApp (EVar "run") (EListLit)) (arm (PCon "Ok" (PAs "ran" (PTuple PWild (PVar "out") PWild))) () (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EVar "prefix"))) (EApp (EVar "splitNl") (EVar "out"))) (EApp (EApp (EApp (EApp (EApp (EVar "armDecode") (EVar "backend")) (EVar "nonce")) (EVar "arm")) (EVar "ran")) (EVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "arm")))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "armAlone") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "arm")))))))
(DTypeSig false "armSection" (TyFun (TyCon "String") (TyFun (TyCon "Arm") (TyCon "Section"))))
(DFunDef false "armSection" ((PVar "nonce") (PCon "DocArm" (PVar "batch"))) (EApp (EApp (EApp (EVar "doctestSection") (EVar "nonce")) (EFieldAccess (EVar "batch") "examples")) (EFieldAccess (EVar "batch") "bindings")))
(DFunDef false "armSection" ((PVar "nonce") (PCon "TestArm" (PVar "first") (PVar "tests"))) (EApp (EApp (EApp (EVar "testSection") (EVar "nonce")) (EVar "first")) (EVar "tests")))
(DFunDef false "armSection" ((PVar "nonce") (PCon "PropArm" (PVar "plan") (PVar "modules"))) (EApp (EApp (EApp (EVar "propSection") (EVar "nonce")) (EVar "modules")) (EVar "plan")))
(DTypeSig false "armDecode" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "Arm") (TyFun (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))) (TyEffect ("IO") None (TyCon "ArmOut"))))))))
(DFunDef false "armDecode" ((PVar "backend") (PVar "nonce") (PCon "DocArm" (PVar "batch")) (PTuple (PVar "code") (PVar "out") (PVar "errOut")) PWild) (EBlock (DoLet false false (PRec "DoctestBatch" ((rf "examples" None) (rf "bindings" None)) false) (EVar "batch")) (DoLet false false (PVar "rendered") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "doctestRendered") (EVar "backend")) (EVar "nonce")) (EVar "examples")) (EVar "bindings")) (EVar "code")) (EVar "out")) (EVar "errOut"))) (DoExpr (EApp (EVar "DocOut") (EApp (EApp (EVar "buildDetailsFrom") (EVar "rendered")) (EVar "batch"))))))
(DFunDef false "armDecode" ((PVar "backend") (PVar "nonce") (PCon "TestArm" (PVar "first") (PVar "tests")) (PVar "ran") (PVar "rerun")) (EApp (EVar "TestOut") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testResultsResumed") (EVar "backend")) (EVar "nonce")) (EVar "first")) (EVar "tests")) (EVar "ran")) (EVar "rerun"))))
(DFunDef false "armDecode" ((PVar "backend") (PVar "nonce") (PCon "PropArm" (PVar "plan") PWild) (PTuple (PVar "code") (PVar "out") (PVar "errOut")) PWild) (EApp (EVar "PropOut") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "propResultsFromRun") (EVar "backend")) (EVar "nonce")) (EVar "plan")) (EVar "code")) (EVar "out")) (EVar "errOut"))))
(DTypeSig false "armAlone" (TyFun (TyCon "ProbeBackend") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Arm") (TyEffect ("IO") None (TyCon "ArmOut"))))))))
(DFunDef false "armAlone" ((PVar "backend") (PVar "target") (PVar "tsrc") (PVar "userDecls") (PCon "DocArm" (PVar "batch"))) (EApp (EVar "DocOut") (EApp (EApp (EApp (EApp (EApp (EVar "runNativeDoctests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "userDecls")) (EVar "batch"))))
(DFunDef false "armAlone" ((PVar "backend") (PVar "target") (PVar "tsrc") PWild (PCon "TestArm" PWild (PVar "tests"))) (EApp (EVar "TestOut") (EApp (EApp (EApp (EApp (EVar "runNativeTests") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "tests"))))
(DFunDef false "armAlone" ((PVar "backend") (PVar "target") (PVar "tsrc") PWild (PCon "PropArm" (PVar "plan") (PVar "modules"))) (EApp (EVar "PropOut") (EApp (EApp (EApp (EApp (EApp (EVar "runNativePropPlan") (EVar "backend")) (EVar "target")) (EVar "tsrc")) (EVar "modules")) (EVar "plan"))))
(DTypeSig false "armOuts" (TyFun (TyFun (TyCon "ArmOut") (TyApp (TyCon "Option") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyCon "ArmOut")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "armOuts" (PWild (PList)) (EListLit))
(DFunDef false "armOuts" ((PVar "pick") (PCons (PVar "out") (PVar "rest"))) (EMatch (EApp (EVar "pick") (EVar "out")) (arm (PCon "Some" (PVar "x")) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "armOuts") (EVar "pick")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "armOuts") (EVar "pick")) (EVar "rest")))))
(DTypeSig false "doctestOut" (TyFun (TyApp (TyCon "List") (TyCon "ArmOut")) (TyCon "RunResult")))
(DFunDef false "doctestOut" ((PVar "outs")) (EMatch (EApp (EApp (EVar "armOuts") (EVar "docResult")) (EVar "outs")) (arm (PCons (PVar "result") PWild) () (EVar "result")) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))))
(DTypeSig false "docResult" (TyFun (TyCon "ArmOut") (TyApp (TyCon "Option") (TyCon "RunResult"))))
(DFunDef false "docResult" ((PCon "DocOut" (PVar "result"))) (EApp (EVar "Some") (EVar "result")))
(DFunDef false "docResult" (PWild) (EVar "None"))
(DTypeSig false "testOuts" (TyFun (TyApp (TyCon "List") (TyCon "ArmOut")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "ExResult")))))
(DFunDef false "testOuts" ((PVar "outs")) (EApp (EApp (EVar "armOuts") (EVar "testResult")) (EVar "outs")))
(DTypeSig false "testResult" (TyFun (TyCon "ArmOut") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ExResult")))))
(DFunDef false "testResult" ((PCon "TestOut" (PVar "results"))) (EApp (EVar "Some") (EVar "results")))
(DFunDef false "testResult" (PWild) (EVar "None"))
(DTypeSig false "propOut" (TyFun (TyApp (TyCon "List") (TyCon "ArmOut")) (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "propOut" ((PVar "outs")) (EMatch (EApp (EApp (EVar "armOuts") (EVar "propResult")) (EVar "outs")) (arm (PCons (PVar "rows") PWild) () (EVar "rows")) (arm (PList) () (EListLit))))
(DTypeSig false "propResult" (TyFun (TyCon "ArmOut") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PropResult")))))
(DFunDef false "propResult" ((PCon "PropOut" (PVar "rows"))) (EApp (EVar "Some") (EVar "rows")))
(DFunDef false "propResult" (PWild) (EVar "None"))
