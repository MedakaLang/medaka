# META
source_lines=236
stages=DESUGAR,MARK
# SOURCE
-- Links a native program: its IR and units, the C runtime, Boehm GC and the libraries.

import driver.build_report.{BuildReport(..), buildErr}
import driver.clang_flags.{
  gcSectionsCflags, gcSectionsLinkFlag, detectLto, plainLinker, ltoCflags,
  ltoLinkFlags, ltoCacheFlags, BuildProfile(..), resolveProfile, cDevFilesHint,
  gccLookupFlags
}
import driver.find_libgc.{detectGC, gcSharedLibs, libgcMissingError}
import driver.build_output.{finishedAt}
import driver.link_inputs.{libLinkFlags}
import driver.build_stamp.{provenanceObject}
import driver.prelude_object.{preludeObjOf}
import driver.runtime_object.{
  RuntimeCompile(..), runtimeFlags, objCacheDir, cachedRtObj, rtObjNote
}
import support.path.{hostTextAt, dirOf, joinPath}
import support.util.{envOr, splitOnChar}
import io.{runCommandOk}
import driver.build_vm_runtime.{linkVmRuntime, runtimeUnitArchive}
import driver.unit_objects.{unitObjects}
import support.timer.{perfEnabled, now, emitPhase}
import driver.link_libraries.{ForeignLib(..)}

-- One clang link: the IR, the C runtime, where the binary goes, and the scratch
-- dir the probes write into.  `ljInput` is the source entry, named in the
-- link's messages.
public export data LinkJob = LinkJob {
  ljCc : String,
  ljRtC : String,
  ljLlPath : String,
  ljOut : String,
  ljInput : String,
  ljTmpDir : String,
  ljProfile : BuildProfile,
  -- runs the emitter once more, for the units a damaged store no longer holds;
  -- whether it wrote them
  ljEmitAgain : Unit -> <IO> Bool,
}

-- Links the program: its IR, the C runtime, Boehm GC and the foreign libraries.  The libraries
-- were looked for before the emitter ran (`foreignLibErr`); their flags stand after the objects,
-- whose symbols they resolve, and before libgc's.
export
clangLink : LinkJob ->
  String ->
  List ForeignLib ->
  Bool ->
  <IO> Result BuildReport BuildReport
clangLink job projRoot libs stampBuild =
  let stamp =
    if stampBuild then
      provenanceObject job.ljCc job.ljTmpDir projRoot
    else
      Ok ""
  match stamp
    Err e => buildErr e
    Ok provObj => clangLinkGo job (libLinkFlags libs) provObj

-- Starts the clock before `detectGC`, so that its time is in the build's `[perf]` rows.
clangLinkGo : LinkJob ->
  List String ->
  String ->
  <IO> Result BuildReport BuildReport
clangLinkGo job libFlags provObj =
  clangLinkTimed job libFlags provObj (perfEnabled ()) (now ())

clangLinkTimed : LinkJob ->
  List String ->
  String ->
  Bool ->
  Float ->
  <IO> Result BuildReport BuildReport
clangLinkTimed job libFlags provObj perfOn tLink0 =
  let cc = job.ljCc
  let rtC = job.ljRtC
  let llPath = job.ljLlPath
  let outPath = job.ljOut
  let inputAbs = job.ljInput
  let tmpDir = job.ljTmpDir
  match detectGC cc (dirOf rtC) tmpDir
    None => buildErr (libgcMissingError ())
    Some (gcCflags, gcLibs) =>
      -- `detectGC` starts other programs, so its time has a row of its own.
      let tGcProbe = now ()
      emitPhase perfOn "gc-probe" (tGcProbe - tLink0) cc
      let (optFlag, ltoAllowed) = resolveProfile job.ljProfile
      let lto = if ltoAllowed then detectLto cc else None
      -- The runtime is linked from an object: the one MEDAKA_RT_OBJ names (a gate that does hundreds
      -- of builds makes it once with `--emit-rt-obj`), else the cache's (`cachedRtObj`), else compiled
      -- here from its source.  The binary is the same bytes each way.  `--emit-rt-obj` writes ThinLTO
      -- bitcode wherever LTO is detected, which a link whose profile switches LTO off cannot read;
      -- that link takes the cache and not the named object.
      let rtObjEnv = if ltoAllowed then envOr "MEDAKA_RT_OBJ" "" else ""
      let rtCached =
        if rtObjEnv /= "" && fileExists rtObjEnv then
          rtObjEnv
        else
          cachedRtObj RuntimeCompile {
            rcCc = cc,
            rcSource = rtC,
            rcFlags = runtimeFlags optFlag gcCflags lto,
          }
      let rtInput = if rtCached == "" then rtC else rtCached
      let tRtObj = now ()
      emitPhase
        perfOn
        "rt-obj"
        (tRtObj - tGcProbe)
        (rtObjNote rtObjEnv rtCached)
      -- The prelude from its own object when one is named (`preludeObjOf`): the emitter was then told
      -- to emit the program alone.  The object defines `@mdk_core__*` and `@mdk_impl_*`, and the
      -- program's IR its own code, the `@mdk_disp_*` dispatchers and `@mdk_program_main`.
      let preludeObj = preludeObjOf ()
      let unitFlags = [optFlag, "-pthread"] ++ gcSectionsCflags ++ gcCflags
      let cacheDir = objCacheDir ()
      let runtimeInputs = do
        process <- runtimeUnitArchive
          cc
          (dirOf rtC)
          "process"
          unitFlags
          cacheDir
          tmpDir
        stdio <- runtimeUnitArchive
          cc
          (dirOf rtC)
          "stdio"
          unitFlags
          cacheDir
          tmpDir
        vm <- linkVmRuntime cc (dirOf rtC) unitFlags cacheDir tmpDir
        -- A linker reads archives left to right, and the VM's extern
        -- adapters call into the process runtime.
        Ok (vm ++ [process, stdio])
      -- The units of a unit build, each as its object when the cache holds or
      -- can make one.  A link with LTO takes bitcode objects, made under the
      -- flag that asks for them.
      let objectsOf units =
        unitObjects
          cc
          (unitFlags ++ ltoCflags lto)
          (envOr "MEDAKA_NO_OBJ_CACHE" "" == "")
          units
      let firstMade = objectsOf (unitInputsBeside llPath)
      -- A unit found damaged is out of the store, and an emission lowers it to
      -- the same key: the entry's IR and every other unit stand.
      let unitMade =
        if firstMade.uoDamaged > 0 && job.ljEmitAgain () then
          objectsOf (unitInputsBeside llPath)
        else
          firstMade
      let unitInputs = unitMade.uoInputs
      let tUnits = now ()
      if not (isEmpty unitInputs) then
        emitPhase
          perfOn
          "unit-obj"
          (tUnits - tRtObj)
          "\{intToString unitMade.uoCompiled} compiled, \{intToString unitMade.uoReused} reused"
      let objInputs runtimes =
        if preludeObj == "" then
          [llPath] ++ unitInputs ++ [rtInput] ++ runtimes
        else
          [llPath, preludeObj, rtInput] ++ runtimes
      -- The stamp's object comes last, over the weak, empty definitions of medaka_rt.c.
      let linkInputs process =
        if provObj == "" then
          objInputs process
        else
          objInputs process ++ [provObj]
      -- The runtime runs the program on a thread whose stack it sizes itself, so no stack flag is
      -- given; `-pthread` is for that thread, and `-lm` for the math externs.
      let sectionsLink = gcSectionsLinkFlag ()
      let plainLd = plainLinker lto cc
      let gccLookup = gccLookupFlags cc
      let argsWith =
        made process libs =>
          [optFlag, "-pthread"]
            ++ ltoLinkFlags lto
            ++ plainLd
            ++ gccLookup
            ++ ltoCacheFlags lto cacheDir
            ++ gcSectionsCflags
            ++ gcCflags
            ++ linkInputs process
            ++ libFlags
            ++ libs
            ++ [sectionsLink, "-lm", "-o", made]
      finishedAt tmpDir outPath (made =>
        let ccRes = do
          process <- runtimeInputs
          _ <- linkWithGcFallback cc (argsWith made process) gcLibs
          programThere cc made outPath
        let tClang = now ()
        emitPhase perfOn "clang" (tClang - tUnits) inputAbs
        match ccRes
          Err e =>
            Err "error: linking \{inputAbs} failed\n\{e}\{cDevFilesHint e}"
          Ok _ => Ok "built \{inputAbs} -> \{outPath}")

-- What is wrong with [made], the program for [outPath], after a link [cc]
-- reported as done: no file there, or an empty one.  The build would otherwise
-- exit 0 with nothing to run.  A path that is not a regular file
-- (`-o /dev/null`) is left alone.
programThere : String -> String -> String -> <IO> Result String Unit
programThere cc made outPath = match statFile made
  Err why =>
    Err
      "\{cc} exited 0 and left no program at \{outPath}: \{hostTextAt made why}"
  Ok (0, _, True, _) =>
    Err
      "\{cc} exited 0 and left \{outPath} empty (0 bytes); if a second run fails the same way, report the command line."
  Ok _ => Ok ()

-- A link against libgc.a that fails is retried once against the shared library,
-- so an archive this toolchain cannot link (non-PIC, or another compiler's LTO
-- objects) costs a second link instead of the build.  A failed retry reports its
-- own error, the one a build that never saw the archive would have given.
linkWithGcFallback : String ->
  (List String -> List String) ->
  List String ->
  <IO> Result String (String, String)
linkWithGcFallback cc argsWith gcLibs = match runCommandOk cc (argsWith gcLibs)
  Ok out => Ok out
  Err e =>
    let shared = gcSharedLibs gcLibs
    if shared == gcLibs then Err e else runCommandOk cc (argsWith shared)

-- The units a unit build's emitter wrote for the entry at [llPath], as its
-- manifest lists them.
unitInputsBeside : String -> <IO> List String
unitInputsBeside llPath =
  match readFile (joinPath (joinPath (dirOf llPath) "units") "manifest")
    Ok text => filter (/= "") (splitOnChar '\n' text)
    Err _ => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "gcSectionsCflags" false) (mem "gcSectionsLinkFlag" false) (mem "detectLto" false) (mem "plainLinker" false) (mem "ltoCflags" false) (mem "ltoLinkFlags" false) (mem "ltoCacheFlags" false) (mem "BuildProfile" true) (mem "resolveProfile" false) (mem "cDevFilesHint" false) (mem "gccLookupFlags" false))))
(DUse false (UseGroup ("driver" "find_libgc") ((mem "detectGC" false) (mem "gcSharedLibs" false) (mem "libgcMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "finishedAt" false))))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "libLinkFlags" false))))
(DUse false (UseGroup ("driver" "build_stamp") ((mem "provenanceObject" false))))
(DUse false (UseGroup ("driver" "prelude_object") ((mem "preludeObjOf" false))))
(DUse false (UseGroup ("driver" "runtime_object") ((mem "RuntimeCompile" true) (mem "runtimeFlags" false) (mem "objCacheDir" false) (mem "cachedRtObj" false) (mem "rtObjNote" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "linkVmRuntime" false) (mem "runtimeUnitArchive" false))))
(DUse false (UseGroup ("driver" "unit_objects") ((mem "unitObjects" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DData Public "LinkJob" () ((variant "LinkJob" (ConNamed (field "ljCc" (TyCon "String")) (field "ljRtC" (TyCon "String")) (field "ljLlPath" (TyCon "String")) (field "ljOut" (TyCon "String")) (field "ljInput" (TyCon "String")) (field "ljTmpDir" (TyCon "String")) (field "ljProfile" (TyCon "BuildProfile")) (field "ljEmitAgain" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))))) ())
(DTypeSig true "clangLink" (TyFun (TyCon "LinkJob") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "clangLink" ((PVar "job") (PVar "projRoot") (PVar "libs") (PVar "stampBuild")) (EBlock (DoLet false false (PVar "stamp") (EIf (EVar "stampBuild") (EApp (EApp (EApp (EVar "provenanceObject") (EFieldAccess (EVar "job") "ljCc")) (EFieldAccess (EVar "job") "ljTmpDir")) (EVar "projRoot")) (EApp (EVar "Ok") (ELit (LString ""))))) (DoExpr (EMatch (EVar "stamp") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "Ok" (PVar "provObj")) () (EApp (EApp (EApp (EVar "clangLinkGo") (EVar "job")) (EApp (EVar "libLinkFlags") (EVar "libs"))) (EVar "provObj")))))))
(DTypeSig false "clangLinkGo" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "clangLinkGo" ((PVar "job") (PVar "libFlags") (PVar "provObj")) (EApp (EApp (EApp (EApp (EApp (EVar "clangLinkTimed") (EVar "job")) (EVar "libFlags")) (EVar "provObj")) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "clangLinkTimed" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "clangLinkTimed" ((PVar "job") (PVar "libFlags") (PVar "provObj") (PVar "perfOn") (PVar "tLink0")) (EBlock (DoLet false false (PVar "cc") (EFieldAccess (EVar "job") "ljCc")) (DoLet false false (PVar "rtC") (EFieldAccess (EVar "job") "ljRtC")) (DoLet false false (PVar "llPath") (EFieldAccess (EVar "job") "ljLlPath")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "job") "ljOut")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "job") "ljInput")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "job") "ljTmpDir")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "gcLibs"))) () (EBlock (DoLet false false (PVar "tGcProbe") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "gc-probe"))) (EBinOp "-" (EVar "tGcProbe") (EVar "tLink0"))) (EVar "cc"))) (DoLet false false (PTuple (PVar "optFlag") (PVar "ltoAllowed")) (EApp (EVar "resolveProfile") (EFieldAccess (EVar "job") "ljProfile"))) (DoLet false false (PVar "lto") (EIf (EVar "ltoAllowed") (EApp (EVar "detectLto") (EVar "cc")) (EVar "None"))) (DoLet false false (PVar "rtObjEnv") (EIf (EVar "ltoAllowed") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_RT_OBJ"))) (ELit (LString ""))) (ELit (LString "")))) (DoLet false false (PVar "rtCached") (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "rtObjEnv"))) (EVar "rtObjEnv") (EApp (EVar "cachedRtObj") (ERecordCreate "RuntimeCompile" ((fa "rcCc" (EVar "cc")) (fa "rcSource" (EVar "rtC")) (fa "rcFlags" (EApp (EApp (EApp (EVar "runtimeFlags") (EVar "optFlag")) (EVar "gcCflags")) (EVar "lto")))))))) (DoLet false false (PVar "rtInput") (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (EVar "rtC") (EVar "rtCached"))) (DoLet false false (PVar "tRtObj") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "rt-obj"))) (EBinOp "-" (EVar "tRtObj") (EVar "tGcProbe"))) (EApp (EApp (EVar "rtObjNote") (EVar "rtObjEnv")) (EVar "rtCached")))) (DoLet false false (PVar "preludeObj") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoLet false false (PVar "unitFlags") (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags"))) (DoLet false false (PVar "cacheDir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoLet false false (PVar "runtimeInputs") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runtimeUnitArchive") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "process"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runtimeUnitArchive") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "stdio"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "stdio")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "linkVmRuntime") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "vm")) (EApp (EVar "Ok") (EBinOp "++" (EVar "vm") (EListLit (EVar "process") (EVar "stdio"))))))))))) (DoLet false true (PVar "objectsOf") (ELam ((PVar "units")) (EApp (EApp (EApp (EApp (EVar "unitObjects") (EVar "cc")) (EBinOp "++" (EVar "unitFlags") (EApp (EVar "ltoCflags") (EVar "lto")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString "")))) (EVar "units")))) (DoLet false false (PVar "firstMade") (EApp (EVar "objectsOf") (EApp (EVar "unitInputsBeside") (EVar "llPath")))) (DoLet false false (PVar "unitMade") (EIf (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "firstMade") "uoDamaged") (ELit (LInt 0))) (EApp (EFieldAccess (EVar "job") "ljEmitAgain") (ELit LUnit))) (EApp (EVar "objectsOf") (EApp (EVar "unitInputsBeside") (EVar "llPath"))) (EVar "firstMade"))) (DoLet false false (PVar "unitInputs") (EFieldAccess (EVar "unitMade") "uoInputs")) (DoLet false false (PVar "tUnits") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "unitInputs"))) (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "unit-obj"))) (EBinOp "-" (EVar "tUnits") (EVar "tRtObj"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "unitMade") "uoCompiled")))) (ELit (LString " compiled, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "unitMade") "uoReused")))) (ELit (LString " reused")))) (ELit LUnit))) (DoLet false true (PVar "objInputs") (ELam ((PVar "runtimes")) (EIf (EBinOp "==" (EVar "preludeObj") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "llPath")) (EVar "unitInputs")) (EListLit (EVar "rtInput"))) (EVar "runtimes")) (EBinOp "++" (EListLit (EVar "llPath") (EVar "preludeObj") (EVar "rtInput")) (EVar "runtimes"))))) (DoLet false true (PVar "linkInputs") (ELam ((PVar "process")) (EIf (EBinOp "==" (EVar "provObj") (ELit (LString ""))) (EApp (EVar "objInputs") (EVar "process")) (EBinOp "++" (EApp (EVar "objInputs") (EVar "process")) (EListLit (EVar "provObj")))))) (DoLet false false (PVar "sectionsLink") (EApp (EVar "gcSectionsLinkFlag") (ELit LUnit))) (DoLet false false (PVar "plainLd") (EApp (EApp (EVar "plainLinker") (EVar "lto")) (EVar "cc"))) (DoLet false false (PVar "gccLookup") (EApp (EVar "gccLookupFlags") (EVar "cc"))) (DoLet false false (PVar "argsWith") (ELam ((PVar "made") (PVar "process") (PVar "libs")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EApp (EVar "ltoLinkFlags") (EVar "lto"))) (EVar "plainLd")) (EVar "gccLookup")) (EApp (EApp (EVar "ltoCacheFlags") (EVar "lto")) (EVar "cacheDir"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "linkInputs") (EVar "process"))) (EVar "libFlags")) (EVar "libs")) (EListLit (EVar "sectionsLink") (ELit (LString "-lm")) (ELit (LString "-o")) (EVar "made"))))) (DoExpr (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outPath")) (ELam ((PVar "made")) (EBlock (DoLet false false (PVar "ccRes") (EApp (EApp (EVar "$core.andThen") (EVar "runtimeInputs")) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "linkWithGcFallback") (EVar "cc")) (EApp (EApp (EVar "argsWith") (EVar "made")) (EVar "process"))) (EVar "gcLibs"))) (ELam (PWild) (EApp (EApp (EApp (EVar "programThere") (EVar "cc")) (EVar "made")) (EVar "outPath"))))))) (DoLet false false (PVar "tClang") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "clang"))) (EBinOp "-" (EVar "tClang") (EVar "tUnits"))) (EVar "inputAbs"))) (DoExpr (EMatch (EVar "ccRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: linking ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "cDevFilesHint") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))))))
(DTypeSig false "programThere" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "programThere" ((PVar "cc") (PVar "made") (PVar "outPath")) (EMatch (EApp (EVar "statFile") (EVar "made")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " exited 0 and left no program at "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "made")) (EVar "why")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild (PCon "True") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " exited 0 and left "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " empty (0 bytes); if a second run fails the same way, report the command line."))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "linkWithGcFallback" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "linkWithGcFallback" ((PVar "cc") (PVar "argsWith") (PVar "gcLibs")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "gcLibs"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "shared") (EApp (EVar "gcSharedLibs") (EVar "gcLibs"))) (DoExpr (EIf (EBinOp "==" (EVar "shared") (EVar "gcLibs")) (EApp (EVar "Err") (EVar "e")) (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "shared")))))))))
(DTypeSig false "unitInputsBeside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unitInputsBeside" ((PVar "llPath")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "llPath"))) (ELit (LString "units")))) (ELit (LString "manifest")))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\n"))) (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "gcSectionsCflags" false) (mem "gcSectionsLinkFlag" false) (mem "detectLto" false) (mem "plainLinker" false) (mem "ltoCflags" false) (mem "ltoLinkFlags" false) (mem "ltoCacheFlags" false) (mem "BuildProfile" true) (mem "resolveProfile" false) (mem "cDevFilesHint" false) (mem "gccLookupFlags" false))))
(DUse false (UseGroup ("driver" "find_libgc") ((mem "detectGC" false) (mem "gcSharedLibs" false) (mem "libgcMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "finishedAt" false))))
(DUse false (UseGroup ("driver" "link_inputs") ((mem "libLinkFlags" false))))
(DUse false (UseGroup ("driver" "build_stamp") ((mem "provenanceObject" false))))
(DUse false (UseGroup ("driver" "prelude_object") ((mem "preludeObjOf" false))))
(DUse false (UseGroup ("driver" "runtime_object") ((mem "RuntimeCompile" true) (mem "runtimeFlags" false) (mem "objCacheDir" false) (mem "cachedRtObj" false) (mem "rtObjNote" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "splitOnChar" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "linkVmRuntime" false) (mem "runtimeUnitArchive" false))))
(DUse false (UseGroup ("driver" "unit_objects") ((mem "unitObjects" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false) (mem "now" false) (mem "emitPhase" false))))
(DUse false (UseGroup ("driver" "link_libraries") ((mem "ForeignLib" true))))
(DData Public "LinkJob" () ((variant "LinkJob" (ConNamed (field "ljCc" (TyCon "String")) (field "ljRtC" (TyCon "String")) (field "ljLlPath" (TyCon "String")) (field "ljOut" (TyCon "String")) (field "ljInput" (TyCon "String")) (field "ljTmpDir" (TyCon "String")) (field "ljProfile" (TyCon "BuildProfile")) (field "ljEmitAgain" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))))) ())
(DTypeSig true "clangLink" (TyFun (TyCon "LinkJob") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ForeignLib")) (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))))))
(DFunDef false "clangLink" ((PVar "job") (PVar "projRoot") (PVar "libs") (PVar "stampBuild")) (EBlock (DoLet false false (PVar "stamp") (EIf (EVar "stampBuild") (EApp (EApp (EApp (EVar "provenanceObject") (EFieldAccess (EVar "job") "ljCc")) (EFieldAccess (EVar "job") "ljTmpDir")) (EVar "projRoot")) (EApp (EVar "Ok") (ELit (LString ""))))) (DoExpr (EMatch (EVar "stamp") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EVar "e"))) (arm (PCon "Ok" (PVar "provObj")) () (EApp (EApp (EApp (EVar "clangLinkGo") (EVar "job")) (EApp (EVar "libLinkFlags") (EVar "libs"))) (EVar "provObj")))))))
(DTypeSig false "clangLinkGo" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "clangLinkGo" ((PVar "job") (PVar "libFlags") (PVar "provObj")) (EApp (EApp (EApp (EApp (EApp (EVar "clangLinkTimed") (EVar "job")) (EVar "libFlags")) (EVar "provObj")) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "now") (ELit LUnit))))
(DTypeSig false "clangLinkTimed" (TyFun (TyCon "LinkJob") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Float") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))))
(DFunDef false "clangLinkTimed" ((PVar "job") (PVar "libFlags") (PVar "provObj") (PVar "perfOn") (PVar "tLink0")) (EBlock (DoLet false false (PVar "cc") (EFieldAccess (EVar "job") "ljCc")) (DoLet false false (PVar "rtC") (EFieldAccess (EVar "job") "ljRtC")) (DoLet false false (PVar "llPath") (EFieldAccess (EVar "job") "ljLlPath")) (DoLet false false (PVar "outPath") (EFieldAccess (EVar "job") "ljOut")) (DoLet false false (PVar "inputAbs") (EFieldAccess (EVar "job") "ljInput")) (DoLet false false (PVar "tmpDir") (EFieldAccess (EVar "job") "ljTmpDir")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "gcLibs"))) () (EBlock (DoLet false false (PVar "tGcProbe") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "gc-probe"))) (EBinOp "-" (EVar "tGcProbe") (EVar "tLink0"))) (EVar "cc"))) (DoLet false false (PTuple (PVar "optFlag") (PVar "ltoAllowed")) (EApp (EVar "resolveProfile") (EFieldAccess (EVar "job") "ljProfile"))) (DoLet false false (PVar "lto") (EIf (EVar "ltoAllowed") (EApp (EVar "detectLto") (EVar "cc")) (EVar "None"))) (DoLet false false (PVar "rtObjEnv") (EIf (EVar "ltoAllowed") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_RT_OBJ"))) (ELit (LString ""))) (ELit (LString "")))) (DoLet false false (PVar "rtCached") (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "rtObjEnv"))) (EVar "rtObjEnv") (EApp (EVar "cachedRtObj") (ERecordCreate "RuntimeCompile" ((fa "rcCc" (EVar "cc")) (fa "rcSource" (EVar "rtC")) (fa "rcFlags" (EApp (EApp (EApp (EVar "runtimeFlags") (EVar "optFlag")) (EVar "gcCflags")) (EVar "lto")))))))) (DoLet false false (PVar "rtInput") (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (EVar "rtC") (EVar "rtCached"))) (DoLet false false (PVar "tRtObj") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "rt-obj"))) (EBinOp "-" (EVar "tRtObj") (EVar "tGcProbe"))) (EApp (EApp (EVar "rtObjNote") (EVar "rtObjEnv")) (EVar "rtCached")))) (DoLet false false (PVar "preludeObj") (EApp (EVar "preludeObjOf") (ELit LUnit))) (DoLet false false (PVar "unitFlags") (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags"))) (DoLet false false (PVar "cacheDir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoLet false false (PVar "runtimeInputs") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runtimeUnitArchive") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "process"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runtimeUnitArchive") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (ELit (LString "stdio"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "stdio")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "linkVmRuntime") (EVar "cc")) (EApp (EVar "dirOf") (EVar "rtC"))) (EVar "unitFlags")) (EVar "cacheDir")) (EVar "tmpDir"))) (ELam ((PVar "vm")) (EApp (EVar "Ok") (EBinOp "++" (EVar "vm") (EListLit (EVar "process") (EVar "stdio"))))))))))) (DoLet false true (PVar "objectsOf") (ELam ((PVar "units")) (EApp (EApp (EApp (EApp (EVar "unitObjects") (EVar "cc")) (EBinOp "++" (EVar "unitFlags") (EApp (EVar "ltoCflags") (EVar "lto")))) (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString "")))) (EVar "units")))) (DoLet false false (PVar "firstMade") (EApp (EVar "objectsOf") (EApp (EVar "unitInputsBeside") (EVar "llPath")))) (DoLet false false (PVar "unitMade") (EIf (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "firstMade") "uoDamaged") (ELit (LInt 0))) (EApp (EFieldAccess (EVar "job") "ljEmitAgain") (ELit LUnit))) (EApp (EVar "objectsOf") (EApp (EVar "unitInputsBeside") (EVar "llPath"))) (EVar "firstMade"))) (DoLet false false (PVar "unitInputs") (EFieldAccess (EVar "unitMade") "uoInputs")) (DoLet false false (PVar "tUnits") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "unitInputs"))) (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "unit-obj"))) (EBinOp "-" (EVar "tUnits") (EVar "tRtObj"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "unitMade") "uoCompiled")))) (ELit (LString " compiled, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "unitMade") "uoReused")))) (ELit (LString " reused")))) (ELit LUnit))) (DoLet false true (PVar "objInputs") (ELam ((PVar "runtimes")) (EIf (EBinOp "==" (EVar "preludeObj") (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "llPath")) (EVar "unitInputs")) (EListLit (EVar "rtInput"))) (EVar "runtimes")) (EBinOp "++" (EListLit (EVar "llPath") (EVar "preludeObj") (EVar "rtInput")) (EVar "runtimes"))))) (DoLet false true (PVar "linkInputs") (ELam ((PVar "process")) (EIf (EBinOp "==" (EVar "provObj") (ELit (LString ""))) (EApp (EVar "objInputs") (EVar "process")) (EBinOp "++" (EApp (EVar "objInputs") (EVar "process")) (EListLit (EVar "provObj")))))) (DoLet false false (PVar "sectionsLink") (EApp (EVar "gcSectionsLinkFlag") (ELit LUnit))) (DoLet false false (PVar "plainLd") (EApp (EApp (EVar "plainLinker") (EVar "lto")) (EVar "cc"))) (DoLet false false (PVar "gccLookup") (EApp (EVar "gccLookupFlags") (EVar "cc"))) (DoLet false false (PVar "argsWith") (ELam ((PVar "made") (PVar "process") (PVar "libs")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "optFlag") (ELit (LString "-pthread"))) (EApp (EVar "ltoLinkFlags") (EVar "lto"))) (EVar "plainLd")) (EVar "gccLookup")) (EApp (EApp (EVar "ltoCacheFlags") (EVar "lto")) (EVar "cacheDir"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "linkInputs") (EVar "process"))) (EVar "libFlags")) (EVar "libs")) (EListLit (EVar "sectionsLink") (ELit (LString "-lm")) (ELit (LString "-o")) (EVar "made"))))) (DoExpr (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outPath")) (ELam ((PVar "made")) (EBlock (DoLet false false (PVar "ccRes") (EApp (EApp (EVar "$core.andThen") (EVar "runtimeInputs")) (ELam ((PVar "process")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "linkWithGcFallback") (EVar "cc")) (EApp (EApp (EVar "argsWith") (EVar "made")) (EVar "process"))) (EVar "gcLibs"))) (ELam (PWild) (EApp (EApp (EApp (EVar "programThere") (EVar "cc")) (EVar "made")) (EVar "outPath"))))))) (DoLet false false (PVar "tClang") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPhase") (EVar "perfOn")) (ELit (LString "clang"))) (EBinOp "-" (EVar "tClang") (EVar "tUnits"))) (EVar "inputAbs"))) (DoExpr (EMatch (EVar "ccRes") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "error: linking ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " failed\n"))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "cDevFilesHint") (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "built ")) (EApp (EVar "$core.display") (EVar "inputAbs"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString "")))))))))))))))))
(DTypeSig false "programThere" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "programThere" ((PVar "cc") (PVar "made") (PVar "outPath")) (EMatch (EApp (EVar "statFile") (EVar "made")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " exited 0 and left no program at "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "made")) (EVar "why")))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild (PCon "True") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " exited 0 and left "))) (EApp (EVar "$core.display") (EVar "outPath"))) (ELit (LString " empty (0 bytes); if a second run fails the same way, report the command line."))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "linkWithGcFallback" (TyFun (TyCon "String") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "linkWithGcFallback" ((PVar "cc") (PVar "argsWith") (PVar "gcLibs")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "gcLibs"))) (arm (PCon "Ok" (PVar "out")) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "shared") (EApp (EVar "gcSharedLibs") (EVar "gcLibs"))) (DoExpr (EIf (EBinOp "==" (EVar "shared") (EVar "gcLibs")) (EApp (EVar "Err") (EVar "e")) (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "argsWith") (EVar "shared")))))))))
(DTypeSig false "unitInputsBeside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unitInputsBeside" ((PVar "llPath")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "llPath"))) (ELit (LString "units")))) (ELit (LString "manifest")))) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\n"))) (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit))))
