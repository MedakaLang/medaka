# META
source_lines=119
stages=DESUGAR,MARK
# SOURCE
-- Finds Boehm GC for a link: its compile flags and its libraries, static where it can be.

import driver.clang_flags.{onDarwin}
import support.util.{envOr}
import string.{endsWith, trimAscii, words}
import support.path.{dirOf, joinPath}

-- libgc's compile and link flags, or `None`.  GC_PREFIX, when set, names an install prefix and
-- nothing else is tried.  Otherwise the first of: the vendored libgc (`bdwgc/prefix` under
-- [runtimeDir], the runtime this build compiles, as runtime/bdwgc/build.sh installs it),
-- pkg-config's, Homebrew's, and a bare `-lgc` that links.  [tmpDir] is the build's scratch
-- directory, where that last probe is written.
export
detectGC : String -> String -> String -> <IO> Option (List String, List String)
detectGC cc runtimeDir tmpDir =
  let gcPrefix = envOr "GC_PREFIX" ""
  let vendored = joinPath runtimeDir "bdwgc/prefix"
  if gcPrefix /= "" then
    detectGCPrefix gcPrefix
  else if fileExists (joinPath vendored "include/gc.h") then
    detectGCPrefix vendored
  else match runCommand "pkg-config" ["--exists", "bdw-gc"]
    -- fail-open-by-design: a pkg-config miss falls through to the brew probe.
    Ok (0, _, _) =>
      let cflags = gcQuery "pkg-config" ["--cflags", "bdw-gc"]
      let archive =
        gcArchiveIn (gcQuery "pkg-config" ["--variable=libdir", "bdw-gc"])
      let libs =
        if archive == "" then
          words (gcQuery "pkg-config" ["--libs", "bdw-gc"])
        else
          gcStaticLibs
            archive
            (words (gcQuery "pkg-config" ["--static", "--libs", "bdw-gc"]))
      Some (words cflags, libs)
    _ => detectGCBrew cc tmpDir

-- The path of the static libgc archive in libDir, or "" when there is none.
-- Linking the archive instead of the shared library lets the linker resolve
-- libgc's thread-local free-list lookup and its internal calls directly, and
-- every allocation pays for those (#503).  Where no archive is installed the
-- build keeps `-lgc`, so a produced binary then needs libgc at run time.
gcArchiveIn : String -> <IO> String
gcArchiveIn libDir =
  let archive = joinPath libDir "libgc.a"
  if libDir /= "" && fileExists archive then archive else ""

-- `pkg-config --static --libs` with `-lgc` replaced by the archive path, which
-- keeps the archive's own dependencies (`-lpthread`, `-ldl` on older glibc).
gcStaticLibs : String -> List String -> List String
gcStaticLibs archive libs = map (t => if t == "-lgc" then archive else t) libs

-- The inverse, for the link retry: each libgc archive path becomes `-L<its dir>
-- -lgc`.  Flags with no archive come back unchanged.
export
gcSharedLibs : List String -> List String
gcSharedLibs libs = flatMap gcSharedFlag libs

gcSharedFlag : String -> List String
gcSharedFlag t =
  if t == "libgc.a" || endsWith "/libgc.a" t then
    ["-L" ++ dirOf t, "-lgc"]
  else
    [t]

-- Link flags for a Boehm GC install prefix: its archive if it has one.
gcPrefixLibs : String -> <IO> List String
gcPrefixLibs prefix =
  let libDir = joinPath prefix "lib"
  let archive = gcArchiveIn libDir
  if archive == "" then ["-L" ++ libDir, "-lgc"] else [archive]

-- The flags of the libgc installed at [prefix], or `None` when it holds no header.
detectGCPrefix : String -> <IO> Option (List String, List String)
detectGCPrefix prefix =
  if fileExists (joinPath prefix "include/gc.h") then
    Some (["-I" ++ joinPath prefix "include"], gcPrefixLibs prefix)
  else
    None

-- fail-open-by-design: a nonzero exit here reports "" — same fallback as
-- a spawn failure below — since the caller has no better flags to offer.
gcQuery : String -> List String -> <IO> String
gcQuery prog args = match runCommand prog args
  Ok (_, out, _) => trimAscii out
  Err _ => ""

detectGCBrew : String -> String -> <IO> Option (List String, List String)
detectGCBrew cc tmpDir = match runCommand "brew" ["--prefix", "bdw-gc"]
  -- fail-open-by-design: a brew miss falls through to the bare -lgc probe.
  Ok (0, out, _) =>
    let prefix = trimAscii out
    if prefix /= "" && fileExists (joinPath prefix "include/gc.h") then
      Some (["-I" ++ joinPath prefix "include"], gcPrefixLibs prefix)
    else
      detectGCBare cc tmpDir
  _ => detectGCBare cc tmpDir

-- Whether a bare `-lgc` links, by compiling a trivial program in the scratch directory.
detectGCBare : String -> String -> <IO> Option (List String, List String)
detectGCBare cc tmpDir =
  let probe = joinPath tmpDir "gcprobe.c"
  let probeOut = joinPath tmpDir "gcprobe.out"
  match writeFile probe "#include <gc.h>\nint main(void){return 0;}\n"
    -- fail-open-by-design: a failed bare-lgc probe reports "no libgc found"
    -- (None), the final detectGC arm, not a build error of its own.
    Err _ => None
    Ok _ => match runCommand cc [probe, "-lgc", "-o", probeOut]
      Ok (0, _, _) => Some ([], ["-lgc"])
      _ => None

-- The error for a libgc that `detectGC` did not find, with the platform's own install command.
export
libgcMissingError : Unit -> <IO> String
libgcMissingError _ =
  if onDarwin () then
    "error: libgc not found; install it with `brew install bdw-gc` or set GC_PREFIX to its prefix"
  else
    "error: libgc not found; install it with `apt install libgc-dev` or set GC_PREFIX to its prefix"
# DESUGAR
(DUse false (UseGroup ("driver" "clang_flags") ((mem "onDarwin" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "trimAscii" false) (mem "words" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DTypeSig true "detectGC" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "detectGC" ((PVar "cc") (PVar "runtimeDir") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "gcPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_PREFIX"))) (ELit (LString "")))) (DoLet false false (PVar "vendored") (EApp (EApp (EVar "joinPath") (EVar "runtimeDir")) (ELit (LString "bdwgc/prefix")))) (DoExpr (EIf (EBinOp "/=" (EVar "gcPrefix") (ELit (LString ""))) (EApp (EVar "detectGCPrefix") (EVar "gcPrefix")) (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "vendored")) (ELit (LString "include/gc.h")))) (EApp (EVar "detectGCPrefix") (EVar "vendored")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--exists")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "cflags") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--cflags")) (ELit (LString "bdw-gc"))))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--variable=libdir")) (ELit (LString "bdw-gc")))))) (DoLet false false (PVar "libs") (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--libs")) (ELit (LString "bdw-gc"))))) (EApp (EApp (EVar "gcStaticLibs") (EVar "archive")) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--static")) (ELit (LString "--libs")) (ELit (LString "bdw-gc")))))))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "words") (EVar "cflags")) (EVar "libs")))))) (arm PWild () (EApp (EApp (EVar "detectGCBrew") (EVar "cc")) (EVar "tmpDir")))))))))
(DTypeSig false "gcArchiveIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "gcArchiveIn" ((PVar "libDir")) (EBlock (DoLet false false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "libDir")) (ELit (LString "libgc.a")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "libDir") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "archive"))) (EVar "archive") (ELit (LString ""))))))
(DTypeSig false "gcStaticLibs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gcStaticLibs" ((PVar "archive") (PVar "libs")) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "-lgc"))) (EVar "archive") (EVar "t")))) (EVar "libs")))
(DTypeSig true "gcSharedLibs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gcSharedLibs" ((PVar "libs")) (EApp (EApp (EVar "flatMap") (EVar "gcSharedFlag")) (EVar "libs")))
(DTypeSig false "gcSharedFlag" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gcSharedFlag" ((PVar "t")) (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString "libgc.a"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/libgc.a"))) (EVar "t"))) (EListLit (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "dirOf") (EVar "t"))) (ELit (LString "-lgc"))) (EListLit (EVar "t"))))
(DTypeSig false "gcPrefixLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gcPrefixLibs" ((PVar "prefix")) (EBlock (DoLet false false (PVar "libDir") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "lib")))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EVar "libDir"))) (DoExpr (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EListLit (EBinOp "++" (ELit (LString "-L")) (EVar "libDir")) (ELit (LString "-lgc"))) (EListLit (EVar "archive"))))))
(DTypeSig false "detectGCPrefix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "detectGCPrefix" ((PVar "prefix")) (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include/gc.h")))) (EApp (EVar "Some") (ETuple (EListLit (EBinOp "++" (ELit (LString "-I")) (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include"))))) (EApp (EVar "gcPrefixLibs") (EVar "prefix")))) (EVar "None")))
(DTypeSig false "gcQuery" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "gcQuery" ((PVar "prog") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "prog")) (EVar "args")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm (PCon "Err" PWild) () (ELit (LString "")))))
(DTypeSig false "detectGCBrew" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGCBrew" ((PVar "cc") (PVar "tmpDir")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "brew"))) (EListLit (ELit (LString "--prefix")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "prefix") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "prefix") (ELit (LString ""))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include/gc.h"))))) (EApp (EVar "Some") (ETuple (EListLit (EBinOp "++" (ELit (LString "-I")) (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include"))))) (EApp (EVar "gcPrefixLibs") (EVar "prefix")))) (EApp (EApp (EVar "detectGCBare") (EVar "cc")) (EVar "tmpDir")))))) (arm PWild () (EApp (EApp (EVar "detectGCBare") (EVar "cc")) (EVar "tmpDir")))))
(DTypeSig false "detectGCBare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGCBare" ((PVar "cc") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "probe") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "gcprobe.c")))) (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "gcprobe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probe")) (ELit (LString "#include <gc.h>\nint main(void){return 0;}\n"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (EVar "probe") (ELit (LString "-lgc")) (ELit (LString "-o")) (EVar "probeOut"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ETuple (EListLit) (EListLit (ELit (LString "-lgc")))))) (arm PWild () (EVar "None"))))))))
(DTypeSig true "libgcMissingError" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "libgcMissingError" (PWild) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (ELit (LString "error: libgc not found; install it with `brew install bdw-gc` or set GC_PREFIX to its prefix")) (ELit (LString "error: libgc not found; install it with `apt install libgc-dev` or set GC_PREFIX to its prefix"))))
# MARK
(DUse false (UseGroup ("driver" "clang_flags") ((mem "onDarwin" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "trimAscii" false) (mem "words" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DTypeSig true "detectGC" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "detectGC" ((PVar "cc") (PVar "runtimeDir") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "gcPrefix") (EApp (EApp (EVar "envOr") (ELit (LString "GC_PREFIX"))) (ELit (LString "")))) (DoLet false false (PVar "vendored") (EApp (EApp (EVar "joinPath") (EVar "runtimeDir")) (ELit (LString "bdwgc/prefix")))) (DoExpr (EIf (EBinOp "/=" (EVar "gcPrefix") (ELit (LString ""))) (EApp (EVar "detectGCPrefix") (EVar "gcPrefix")) (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "vendored")) (ELit (LString "include/gc.h")))) (EApp (EVar "detectGCPrefix") (EVar "vendored")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--exists")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "cflags") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--cflags")) (ELit (LString "bdw-gc"))))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--variable=libdir")) (ELit (LString "bdw-gc")))))) (DoLet false false (PVar "libs") (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--libs")) (ELit (LString "bdw-gc"))))) (EApp (EApp (EVar "gcStaticLibs") (EVar "archive")) (EApp (EVar "words") (EApp (EApp (EVar "gcQuery") (ELit (LString "pkg-config"))) (EListLit (ELit (LString "--static")) (ELit (LString "--libs")) (ELit (LString "bdw-gc")))))))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "words") (EVar "cflags")) (EVar "libs")))))) (arm PWild () (EApp (EApp (EVar "detectGCBrew") (EVar "cc")) (EVar "tmpDir")))))))))
(DTypeSig false "gcArchiveIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "gcArchiveIn" ((PVar "libDir")) (EBlock (DoLet false false (PVar "archive") (EApp (EApp (EVar "joinPath") (EVar "libDir")) (ELit (LString "libgc.a")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "libDir") (ELit (LString ""))) (EApp (EVar "fileExists") (EVar "archive"))) (EVar "archive") (ELit (LString ""))))))
(DTypeSig false "gcStaticLibs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gcStaticLibs" ((PVar "archive") (PVar "libs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EIf (EBinOp "==" (EVar "t") (ELit (LString "-lgc"))) (EVar "archive") (EVar "t")))) (EVar "libs")))
(DTypeSig true "gcSharedLibs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gcSharedLibs" ((PVar "libs")) (EApp (EApp (EDictApp "flatMap") (EVar "gcSharedFlag")) (EVar "libs")))
(DTypeSig false "gcSharedFlag" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "gcSharedFlag" ((PVar "t")) (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString "libgc.a"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/libgc.a"))) (EVar "t"))) (EListLit (EBinOp "++" (ELit (LString "-L")) (EApp (EVar "dirOf") (EVar "t"))) (ELit (LString "-lgc"))) (EListLit (EVar "t"))))
(DTypeSig false "gcPrefixLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gcPrefixLibs" ((PVar "prefix")) (EBlock (DoLet false false (PVar "libDir") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "lib")))) (DoLet false false (PVar "archive") (EApp (EVar "gcArchiveIn") (EVar "libDir"))) (DoExpr (EIf (EBinOp "==" (EVar "archive") (ELit (LString ""))) (EListLit (EBinOp "++" (ELit (LString "-L")) (EVar "libDir")) (ELit (LString "-lgc"))) (EListLit (EVar "archive"))))))
(DTypeSig false "detectGCPrefix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "detectGCPrefix" ((PVar "prefix")) (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include/gc.h")))) (EApp (EVar "Some") (ETuple (EListLit (EBinOp "++" (ELit (LString "-I")) (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include"))))) (EApp (EVar "gcPrefixLibs") (EVar "prefix")))) (EVar "None")))
(DTypeSig false "gcQuery" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "gcQuery" ((PVar "prog") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "prog")) (EVar "args")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm (PCon "Err" PWild) () (ELit (LString "")))))
(DTypeSig false "detectGCBrew" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGCBrew" ((PVar "cc") (PVar "tmpDir")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "brew"))) (EListLit (ELit (LString "--prefix")) (ELit (LString "bdw-gc")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "prefix") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "prefix") (ELit (LString ""))) (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include/gc.h"))))) (EApp (EVar "Some") (ETuple (EListLit (EBinOp "++" (ELit (LString "-I")) (EApp (EApp (EVar "joinPath") (EVar "prefix")) (ELit (LString "include"))))) (EApp (EVar "gcPrefixLibs") (EVar "prefix")))) (EApp (EApp (EVar "detectGCBare") (EVar "cc")) (EVar "tmpDir")))))) (arm PWild () (EApp (EApp (EVar "detectGCBare") (EVar "cc")) (EVar "tmpDir")))))
(DTypeSig false "detectGCBare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "detectGCBare" ((PVar "cc") (PVar "tmpDir")) (EBlock (DoLet false false (PVar "probe") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "gcprobe.c")))) (DoLet false false (PVar "probeOut") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "gcprobe.out")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "probe")) (ELit (LString "#include <gc.h>\nint main(void){return 0;}\n"))) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (EVar "probe") (ELit (LString "-lgc")) (ELit (LString "-o")) (EVar "probeOut"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Some") (ETuple (EListLit) (EListLit (ELit (LString "-lgc")))))) (arm PWild () (EVar "None"))))))))
(DTypeSig true "libgcMissingError" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "libgcMissingError" (PWild) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (ELit (LString "error: libgc not found; install it with `brew install bdw-gc` or set GC_PREFIX to its prefix")) (ELit (LString "error: libgc not found; install it with `apt install libgc-dev` or set GC_PREFIX to its prefix"))))
