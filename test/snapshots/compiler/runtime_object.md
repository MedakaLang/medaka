# META
source_lines=236
stages=DESUGAR,MARK
# SOURCE
-- The C runtime as an object: the cache every native link reads, and `--emit-rt-obj`.

import driver.build_report.{BuildReport(..), buildErr}
import driver.scratch_dir.{makeTempDir, cleanupTempDir}
import driver.clang_flags.{
  gcSectionsCflags, detectLto, ltoCflags, probeClang, clangMissingError,
  clangOptFlag
}
import driver.find_libgc.{detectGC, libgcMissingError}
import driver.build_output.{outputFault, finishedAt}
import driver.native_abi.{nativeHeaderMatchesAbi, nativeAbiError}
import support.util.{envOr}
import string.{trimAscii}
import io.{runCommandOk}
import driver.build_vm_runtime.{
  cachedDigestPath, cachedWhole, recordCached, runtimeDigest, touchEach
}
import driver.cc_version.{ccVersionText}
import support.path.{dirOf, baseOf, cacheRootOf, joinPath}

-- The runtime's object cache.  runtime/medaka_rt.c compiles to the same object for every
-- program on a machine, and that compile is about half the time of a small build, so the
-- object is kept.  It is compiled with the flags an inline compile takes (`runtimeFlags`),
-- and a binary linked from it is the same bytes (test/diff_compiler_rt_obj.sh).  Under
-- ThinLTO the runtime's code is generated at link time, for what the program reaches, so the
-- object then saves the front end and the optimizer alone.
--
-- The prelude has no such cache.  An object of its own loses the inlining of prelude code
-- into the program, which makes a binary larger and a small loop several times slower;
-- MEDAKA_PRELUDE_OBJ (driver/prelude_object.mdk) is for builds whose binaries nobody times.
--
-- The key is the compiler's name and version, the whole flag list, and the contents of
-- medaka_rt.c and of the headers beside it.  The compiler's own source fingerprint is not in
-- it: the object depends on no `.mdk` file.  What the key does not see: the include search
-- path of the environment (CPATH, C_INCLUDE_PATH); a system header or libgc upgraded in place
-- under the same compiler version; and on macOS SDKROOT and MACOSX_DEPLOYMENT_TARGET.
-- MEDAKA_NO_OBJ_CACHE=1, or removing the directory, is the way out of an object made stale by
-- one of those.
--
-- An entry is compiled into a `mktemp` file inside the cache directory and renamed, so a
-- racing build sees no entry or a whole one.
--
-- No fault of the cache fails a build: each path here ends in "", for which the caller
-- compiles medaka_rt.c inline, or in a fresh compile over a damaged entry (`cachedWhole`).
--
-- MEDAKA_NO_OBJ_CACHE (any non-empty value) turns the cache off, MEDAKA_CACHE_DIR moves it,
-- and an explicit MEDAKA_RT_OBJ is linked instead of an entry.

-- Where the object cache lives.  "" = no cache (disabled, or no home to put it
-- in).  Per-USER and shared across projects on purpose: the object is a pure
-- function of medaka_rt.c, its headers and the clang flags, identical for every
-- project on the machine, so a per-project `.medaka/` would store N identical copies and
-- litter user repositories with build droppings for no benefit.
export
objCacheDir : Unit -> <IO> String
objCacheDir _ =
  if envOr "MEDAKA_NO_OBJ_CACHE" "" /= "" then
    ""
  else
    optionOr
      ""
      (cacheRootOf
        (getEnv "MEDAKA_CACHE_DIR")
        (getEnv "XDG_CACHE_HOME")
        (getEnv "HOME"))

-- One compile of the runtime: the C compiler, runtime/medaka_rt.c, and its flags
-- (`runtimeFlags`).
public export data RuntimeCompile = RuntimeCompile {
  rcCc : String,
  rcSource : String,
  rcFlags : List String,
}

-- The flags the runtime is compiled under, wherever it is compiled: at the
-- optimization level [opt], with libgc's [gcCflags], and as ThinLTO bitcode when the link
-- takes it.
export
runtimeFlags : String -> List String -> Option (List String) -> List String
runtimeFlags opt gcCflags lto =
  [opt, "-pthread"] ++ gcSectionsCflags ++ gcCflags ++ ltoCflags lto

-- An unreadable input disables object-cache reuse.  A compiler that cannot
-- report its version is keyed by its name alone.
rtObjCacheKey : RuntimeCompile -> <IO> String
rtObjCacheKey rc =
  let version = resultOr "" (ccVersionText rc.rcCc)
  resultOr
    ""
    (runtimeDigest (debug (rc.rcCc, version, rc.rcFlags)) (dirOf rc.rcSource) [
      baseOf rc.rcSource,
    ])

-- Resolve the cached runtime object, populating the cache on a miss.  Returns
-- the object path, or "" meaning "no cached object — compile the .c inline".
export
cachedRtObj : RuntimeCompile -> <IO> String
cachedRtObj rc =
  let dir = objCacheDir ()
  if dir == "" then
    ""
  else
    let key = rtObjCacheKey rc
    if key == "" then
      ""
    else
      let objPath = joinPath dir "rt-\{key}.o"
      let hit = cachedWhole objPath
      if hit then
        -- Refresh the entry's mtime on every hit (best-effort; a failed touch
        -- costs nothing) so `sweepStaleObjCacheEntries` below ages out only
        -- entries that are genuinely unused, never one this box still hits on
        -- every build.
        bestEffort
          "refreshing the cache entry's mtime; a stale mtime only lets the entry age out early and the next build repopulates it"
          (touchEach [objPath, cachedDigestPath objPath])
        objPath
      else
        populateRtObj rc dir objPath

-- A miss: compiles the runtime into a `mktemp` file inside the cache directory and renames it
-- into place.
populateRtObj : RuntimeCompile -> String -> String -> <IO> String
populateRtObj rc dir objPath = match runCommand "mkdir" ["-p", dir]
  -- fail-open-by-design (all 4 arms below): "" on any failure, per
  -- cachedRtObj's contract above (caller skips the cache entirely and
  -- compiles medaka_rt.c inline instead).

  -- fail-open-by-design: mkdir failure -> "".
  Ok (0, _, _) => match runCommand "mktemp" [joinPath dir "rtobj_XXXXXX"]
    -- fail-open-by-design: mktemp failure -> "".
    Ok (0, tOut, _) =>
      let tmpObj = trimAscii tOut
      if tmpObj == "" then
        ""
      else match (runCommand
        rc.rcCc
        (rc.rcFlags ++ ["-c", rc.rcSource, "-o", tmpObj]))
        -- fail-open-by-design: compile failure -> "".
        Ok (0, _, _) => match runCommand "mv" ["-f", tmpObj, objPath]
          -- fail-open-by-design: mv failure -> "".
          Ok (0, _, _) =>
            -- A population that succeeded is not failed by a sweep of other entries.
            recordCached objPath
            sweepStaleObjCacheEntries dir
            objPath
          _ =>
            bestEffort
              "removing the half-built temp object after a failed mv; a leftover tmp file is harmless"
              (removeFile tmpObj)
            ""
        _ =>
          bestEffort
            "removing the half-built temp object after a failed compile; a leftover tmp file is harmless"
            (removeFile tmpObj)
          ""
    _ => ""
  _ => ""

-- Removes entries no build has read for 30 days: each revision of medaka_rt.c, each compiler
-- and each flag list leaves an entry behind.
--
-- Age is the test, and not a count, because the directory holds entries of several kinds and
-- sizes.  Every reader refreshes an entry's modification time, so an entry in use is never
-- removed, and neither is one being written.
--
-- Only this cache's own names are removed (`rt-*.o`, the `vm-*.a`, `process-*.a` and
-- `stdio-*.a` archives of driver/build_vm_runtime.mdk, and the `.sha256` of each), because
-- MEDAKA_CACHE_DIR may name a directory that holds files medaka did not make.  A new kind of
-- entry adds its pattern here.
--
-- A sweep that fails is ignored: it must not fail a build.
sweepStaleObjCacheEntries : String -> <IO> Unit
sweepStaleObjCacheEntries dir =
  let findArgs = [
    dir, "-maxdepth", "1", "-type", "f", "(", "-name", "rt-*.o", "-o", "-name",
    "rt-*.o.sha256", "-o", "-name", "vm-*.a", "-o", "-name", "vm-*.a.sha256",
    "-o", "-name", "process-*.a", "-o", "-name", "process-*.a.sha256", "-o",
    "-name", "stdio-*.a", "-o", "-name", "stdio-*.a.sha256", ")", "-mtime",
    "+30", "-delete"
  ]
  match runCommand "find" findArgs
    Ok _ => ()
    Err _ => ()

-- The `[perf] rt-obj` row's ops field: which of the three runtime-object paths
-- this build actually took, so the row is self-explaining in a log.
export
rtObjNote : String -> String -> String
rtObjNote rtObjEnv rtCached =
  if rtObjEnv /= "" && rtCached == rtObjEnv then
    "MEDAKA_RT_OBJ (explicit)"
  else if rtCached == "" then
    "inline (no cache)"
  else
    "cache \{rtCached}"

-- `medaka build --emit-rt-obj <path>`: compiles runtime/medaka_rt.c to an object that a link
-- may take in place of the source (MEDAKA_RT_OBJ), under the flags the link itself would have
-- used.  Under `detectLto` the object is ThinLTO bitcode, which `ld -r` cannot merge; a caller
-- that needs a native object sets MEDAKA_NO_LTO for this command and for the builds that link
-- it.
export
emitRtObj : String -> String -> String -> <IO> Result BuildReport BuildReport
emitRtObj cc root outObjPath = match outputFault "--emit-rt-obj" outObjPath
  Some why => buildErr why
  None =>
    if not (nativeHeaderMatchesAbi root) then
      buildErr nativeAbiError
    else match probeClang cc
      None => buildErr (clangMissingError cc)
      Some _ => emitRtObjGo cc root outObjPath

emitRtObjGo : String -> String -> String -> <IO> Result BuildReport BuildReport
emitRtObjGo cc root outObjPath = match makeTempDir ()
  Err e =>
    buildErr
      "error: could not create a scratch directory for the runtime compile: \{e}"
  Ok tmpDir =>
    let res = match detectGC cc (joinPath root "runtime") tmpDir
      None => buildErr (libgcMissingError ())
      Some (gcCflags, _gcLibs) =>
        let optFlag = clangOptFlag ()
        let rtC = joinPath root "runtime/medaka_rt.c"
        let ccArgs =
          made =>
            runtimeFlags optFlag gcCflags (detectLto cc)
              ++ ["-c", rtC, "-o", made]
        finishedAt
          tmpDir
          outObjPath
          (made => match runCommandOk cc (ccArgs made)
            Err e => Err "error: compiling runtime object failed\n\{e}"
            Ok _ => Ok "compiled runtime object -> \{outObjPath}")
    cleanupTempDir tmpDir
    res
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "makeTempDir" false) (mem "cleanupTempDir" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "gcSectionsCflags" false) (mem "detectLto" false) (mem "ltoCflags" false) (mem "probeClang" false) (mem "clangMissingError" false) (mem "clangOptFlag" false))))
(DUse false (UseGroup ("driver" "find_libgc") ((mem "detectGC" false) (mem "libgcMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "outputFault" false) (mem "finishedAt" false))))
(DUse false (UseGroup ("driver" "native_abi") ((mem "nativeHeaderMatchesAbi" false) (mem "nativeAbiError" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "cachedDigestPath" false) (mem "cachedWhole" false) (mem "recordCached" false) (mem "runtimeDigest" false) (mem "touchEach" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersionText" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "cacheRootOf" false) (mem "joinPath" false))))
(DTypeSig true "objCacheDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "objCacheDir" (PWild) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))))
(DData Public "RuntimeCompile" () ((variant "RuntimeCompile" (ConNamed (field "rcCc" (TyCon "String")) (field "rcSource" (TyCon "String")) (field "rcFlags" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "runtimeFlags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "runtimeFlags" ((PVar "opt") (PVar "gcCflags") (PVar "lto")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "opt") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "ltoCflags") (EVar "lto"))))
(DTypeSig false "rtObjCacheKey" (TyFun (TyCon "RuntimeCompile") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "rtObjCacheKey" ((PVar "rc")) (EBlock (DoLet false false (PVar "version") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "ccVersionText") (EFieldAccess (EVar "rc") "rcCc")))) (DoExpr (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "runtimeDigest") (EApp (EVar "debug") (ETuple (EFieldAccess (EVar "rc") "rcCc") (EVar "version") (EFieldAccess (EVar "rc") "rcFlags")))) (EApp (EVar "dirOf") (EFieldAccess (EVar "rc") "rcSource"))) (EListLit (EApp (EVar "baseOf") (EFieldAccess (EVar "rc") "rcSource"))))))))
(DTypeSig true "cachedRtObj" (TyFun (TyCon "RuntimeCompile") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "cachedRtObj" ((PVar "rc")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "rtObjCacheKey") (EVar "rc"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "objPath") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "rt-")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".o"))))) (DoLet false false (PVar "hit") (EApp (EVar "cachedWhole") (EVar "objPath"))) (DoExpr (EIf (EVar "hit") (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "refreshing the cache entry's mtime; a stale mtime only lets the entry age out early and the next build repopulates it"))) (EApp (EVar "touchEach") (EListLit (EVar "objPath") (EApp (EVar "cachedDigestPath") (EVar "objPath")))))) (DoExpr (EVar "objPath"))) (EApp (EApp (EApp (EVar "populateRtObj") (EVar "rc")) (EVar "dir")) (EVar "objPath"))))))))))))
(DTypeSig false "populateRtObj" (TyFun (TyCon "RuntimeCompile") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "populateRtObj" ((PVar "rc") (PVar "dir") (PVar "objPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rtobj_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "tOut") PWild)) () (EBlock (DoLet false false (PVar "tmpObj") (EApp (EVar "trimAscii") (EVar "tOut"))) (DoExpr (EIf (EBinOp "==" (EVar "tmpObj") (ELit (LString ""))) (ELit (LString "")) (EMatch (EApp (EApp (EVar "runCommand") (EFieldAccess (EVar "rc") "rcCc")) (EBinOp "++" (EFieldAccess (EVar "rc") "rcFlags") (EListLit (ELit (LString "-c")) (EFieldAccess (EVar "rc") "rcSource") (ELit (LString "-o")) (EVar "tmpObj")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "tmpObj") (EVar "objPath"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoExpr (EApp (EVar "recordCached") (EVar "objPath"))) (DoExpr (EApp (EVar "sweepStaleObjCacheEntries") (EVar "dir"))) (DoExpr (EVar "objPath")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed mv; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString ""))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed compile; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString "")))))))))) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "sweepStaleObjCacheEntries" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleObjCacheEntries" ((PVar "dir")) (EBlock (DoLet false false (PVar "findArgs") (EListLit (EVar "dir") (ELit (LString "-maxdepth")) (ELit (LString "1")) (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "(")) (ELit (LString "-name")) (ELit (LString "rt-*.o")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "rt-*.o.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "vm-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "vm-*.a.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "process-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "process-*.a.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "stdio-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "stdio-*.a.sha256")) (ELit (LString ")")) (ELit (LString "-mtime")) (ELit (LString "+30")) (ELit (LString "-delete")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig true "rtObjNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rtObjNote" ((PVar "rtObjEnv") (PVar "rtCached")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EBinOp "==" (EVar "rtCached") (EVar "rtObjEnv"))) (ELit (LString "MEDAKA_RT_OBJ (explicit)")) (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (ELit (LString "inline (no cache)")) (EBinOp "++" (EBinOp "++" (ELit (LString "cache ")) (EApp (EVar "$core.display") (EVar "rtCached"))) (ELit (LString ""))))))
(DTypeSig true "emitRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObj" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EApp (EVar "outputFault") (ELit (LString "--emit-rt-obj"))) (EVar "outObjPath")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EIf (EApp (EVar "not") (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "emitRtObjGo") (EVar "cc")) (EVar "root")) (EVar "outObjPath"))))))))
(DTypeSig false "emitRtObjGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObjGo" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the runtime compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime")))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "ccArgs") (ELam ((PVar "made")) (EBinOp "++" (EApp (EApp (EApp (EVar "runtimeFlags") (EVar "optFlag")) (EVar "gcCflags")) (EApp (EVar "detectLto") (EVar "cc"))) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "made"))))) (DoExpr (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outObjPath")) (ELam ((PVar "made")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "ccArgs") (EVar "made"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling runtime object failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled runtime object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))))))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false))))
(DUse false (UseGroup ("driver" "scratch_dir") ((mem "makeTempDir" false) (mem "cleanupTempDir" false))))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "gcSectionsCflags" false) (mem "detectLto" false) (mem "ltoCflags" false) (mem "probeClang" false) (mem "clangMissingError" false) (mem "clangOptFlag" false))))
(DUse false (UseGroup ("driver" "find_libgc") ((mem "detectGC" false) (mem "libgcMissingError" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "outputFault" false) (mem "finishedAt" false))))
(DUse false (UseGroup ("driver" "native_abi") ((mem "nativeHeaderMatchesAbi" false) (mem "nativeAbiError" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("driver" "build_vm_runtime") ((mem "cachedDigestPath" false) (mem "cachedWhole" false) (mem "recordCached" false) (mem "runtimeDigest" false) (mem "touchEach" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersionText" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "cacheRootOf" false) (mem "joinPath" false))))
(DTypeSig true "objCacheDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "objCacheDir" (PWild) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_OBJ_CACHE"))) (ELit (LString ""))) (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME")))))))
(DData Public "RuntimeCompile" () ((variant "RuntimeCompile" (ConNamed (field "rcCc" (TyCon "String")) (field "rcSource" (TyCon "String")) (field "rcFlags" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "runtimeFlags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "runtimeFlags" ((PVar "opt") (PVar "gcCflags") (PVar "lto")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EVar "opt") (ELit (LString "-pthread"))) (EVar "gcSectionsCflags")) (EVar "gcCflags")) (EApp (EVar "ltoCflags") (EVar "lto"))))
(DTypeSig false "rtObjCacheKey" (TyFun (TyCon "RuntimeCompile") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "rtObjCacheKey" ((PVar "rc")) (EBlock (DoLet false false (PVar "version") (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EVar "ccVersionText") (EFieldAccess (EVar "rc") "rcCc")))) (DoExpr (EApp (EApp (EVar "resultOr") (ELit (LString ""))) (EApp (EApp (EApp (EVar "runtimeDigest") (EApp (EMethodRef "debug") (ETuple (EFieldAccess (EVar "rc") "rcCc") (EVar "version") (EFieldAccess (EVar "rc") "rcFlags")))) (EApp (EVar "dirOf") (EFieldAccess (EVar "rc") "rcSource"))) (EListLit (EApp (EVar "baseOf") (EFieldAccess (EVar "rc") "rcSource"))))))))
(DTypeSig true "cachedRtObj" (TyFun (TyCon "RuntimeCompile") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "cachedRtObj" ((PVar "rc")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "objCacheDir") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "rtObjCacheKey") (EVar "rc"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (ELit (LString ""))) (ELit (LString "")) (EBlock (DoLet false false (PVar "objPath") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "rt-")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".o"))))) (DoLet false false (PVar "hit") (EApp (EVar "cachedWhole") (EVar "objPath"))) (DoExpr (EIf (EVar "hit") (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "refreshing the cache entry's mtime; a stale mtime only lets the entry age out early and the next build repopulates it"))) (EApp (EVar "touchEach") (EListLit (EVar "objPath") (EApp (EVar "cachedDigestPath") (EVar "objPath")))))) (DoExpr (EVar "objPath"))) (EApp (EApp (EApp (EVar "populateRtObj") (EVar "rc")) (EVar "dir")) (EVar "objPath"))))))))))))
(DTypeSig false "populateRtObj" (TyFun (TyCon "RuntimeCompile") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "populateRtObj" ((PVar "rc") (PVar "dir") (PVar "objPath")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mktemp"))) (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "rtobj_XXXXXX"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "tOut") PWild)) () (EBlock (DoLet false false (PVar "tmpObj") (EApp (EVar "trimAscii") (EVar "tOut"))) (DoExpr (EIf (EBinOp "==" (EVar "tmpObj") (ELit (LString ""))) (ELit (LString "")) (EMatch (EApp (EApp (EVar "runCommand") (EFieldAccess (EVar "rc") "rcCc")) (EBinOp "++" (EFieldAccess (EVar "rc") "rcFlags") (EListLit (ELit (LString "-c")) (EFieldAccess (EVar "rc") "rcSource") (ELit (LString "-o")) (EVar "tmpObj")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "mv"))) (EListLit (ELit (LString "-f")) (EVar "tmpObj") (EVar "objPath"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoExpr (EApp (EVar "recordCached") (EVar "objPath"))) (DoExpr (EApp (EVar "sweepStaleObjCacheEntries") (EVar "dir"))) (DoExpr (EVar "objPath")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed mv; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString ""))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the half-built temp object after a failed compile; a leftover tmp file is harmless"))) (EApp (EVar "removeFile") (EVar "tmpObj")))) (DoExpr (ELit (LString "")))))))))) (arm PWild () (ELit (LString ""))))) (arm PWild () (ELit (LString "")))))
(DTypeSig false "sweepStaleObjCacheEntries" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleObjCacheEntries" ((PVar "dir")) (EBlock (DoLet false false (PVar "findArgs") (EListLit (EVar "dir") (ELit (LString "-maxdepth")) (ELit (LString "1")) (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "(")) (ELit (LString "-name")) (ELit (LString "rt-*.o")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "rt-*.o.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "vm-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "vm-*.a.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "process-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "process-*.a.sha256")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "stdio-*.a")) (ELit (LString "-o")) (ELit (LString "-name")) (ELit (LString "stdio-*.a.sha256")) (ELit (LString ")")) (ELit (LString "-mtime")) (ELit (LString "+30")) (ELit (LString "-delete")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))))
(DTypeSig true "rtObjNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rtObjNote" ((PVar "rtObjEnv") (PVar "rtCached")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "rtObjEnv") (ELit (LString ""))) (EBinOp "==" (EVar "rtCached") (EVar "rtObjEnv"))) (ELit (LString "MEDAKA_RT_OBJ (explicit)")) (EIf (EBinOp "==" (EVar "rtCached") (ELit (LString ""))) (ELit (LString "inline (no cache)")) (EBinOp "++" (EBinOp "++" (ELit (LString "cache ")) (EApp (EVar "$core.display") (EVar "rtCached"))) (ELit (LString ""))))))
(DTypeSig true "emitRtObj" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObj" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EApp (EVar "outputFault") (ELit (LString "--emit-rt-obj"))) (EVar "outObjPath")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "buildErr") (EVar "why"))) (arm (PCon "None") () (EIf (EApp (EVar "not") (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))) (EApp (EVar "buildErr") (EVar "nativeAbiError")) (EMatch (EApp (EVar "probeClang") (EVar "cc")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "clangMissingError") (EVar "cc")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "emitRtObjGo") (EVar "cc")) (EVar "root")) (EVar "outObjPath"))))))))
(DTypeSig false "emitRtObjGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "emitRtObjGo" ((PVar "cc") (PVar "root") (PVar "outObjPath")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the runtime compile: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EMatch (EApp (EApp (EApp (EVar "detectGC") (EVar "cc")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime")))) (EVar "tmpDir")) (arm (PCon "None") () (EApp (EVar "buildErr") (EApp (EVar "libgcMissingError") (ELit LUnit)))) (arm (PCon "Some" (PTuple (PVar "gcCflags") (PVar "_gcLibs"))) () (EBlock (DoLet false false (PVar "optFlag") (EApp (EVar "clangOptFlag") (ELit LUnit))) (DoLet false false (PVar "rtC") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_rt.c")))) (DoLet false false (PVar "ccArgs") (ELam ((PVar "made")) (EBinOp "++" (EApp (EApp (EApp (EVar "runtimeFlags") (EVar "optFlag")) (EVar "gcCflags")) (EApp (EVar "detectLto") (EVar "cc"))) (EListLit (ELit (LString "-c")) (EVar "rtC") (ELit (LString "-o")) (EVar "made"))))) (DoExpr (EApp (EApp (EApp (EVar "finishedAt") (EVar "tmpDir")) (EVar "outObjPath")) (ELam ((PVar "made")) (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EApp (EVar "ccArgs") (EVar "made"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling runtime object failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "compiled runtime object -> ")) (EApp (EVar "$core.display") (EVar "outObjPath"))) (ELit (LString ""))))))))))))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
