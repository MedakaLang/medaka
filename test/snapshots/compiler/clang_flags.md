# META
source_lines=252
stages=DESUGAR,MARK
# SOURCE
-- The C compiler of a native build and the flags its version and the platform call for.

import fs.{findProgram}
import support.util.{envOr}
import string.{contains, startsWith, trimAscii}
import driver.cc_version.{ccVersionText, installedDir}
import driver.install_root.{installedRoot}
import support.path.{joinPath}

-- The C compiler a native build and its library probes run: `CC`, else the clang this install
-- carries, else the one on `PATH`.
export
buildCc : Unit -> <IO> String
buildCc () = envOr "CC" (optionOr "clang" (carriedClang (installedRoot ())))

-- The clang a release package holds at `toolchain/bin` under its root (scripts/make_dist.sh),
-- with the `ld.lld` of its version beside it.  A checkout and a macOS package hold none.
carriedClang : String -> <IO> Option String
carriedClang root =
  findProgram (joinPath (joinPath root "toolchain/bin") "clang")

-- The link flag with which the carried clang finds the gcc of Amazon Linux on arm64: LLVM's
-- clang looks for gcc's start files under a list of target names that holds Amazon's for
-- x86-64 alone.  Another clang is not given it, since clang 17 and older refuse it.
export
gccLookupFlags : String -> <IO> List String
gccLookupFlags cc =
  if carriedClang (installedRoot ()) == Some cc then
    gccLookupFlagsIn "/usr/lib/gcc"
  else
    []

-- `gccLookupFlags`, given the directory that holds one directory for each gcc target.
gccLookupFlagsIn : String -> <IO> List String
gccLookupFlagsIn gccDir =
  let triple = "aarch64-amazon-linux"
  if fileExists (joinPath gccDir triple) then ["--gcc-triple=\{triple}"] else []

-- Whether the host is Darwin.  A probe that cannot run answers no, so every caller takes the
-- GNU default.
export
onDarwin : Unit -> <IO> Bool
onDarwin _ = match runCommand "uname" ["-s"]
  Ok (0, out, _) => trimAscii out == "Darwin"
  _ => False

-- Each function and global in a section of its own, so that the linker drops the ones nothing
-- reaches.  Dead-code elimination over the source (compiler/ir/dce.mdk) keeps every `impl`
-- whole, since dictionary passing hides which of its methods are called; the linker sees the
-- relocations.
export
gcSectionsCflags : List String
gcSectionsCflags = ["-ffunction-sections", "-fdata-sections"]

-- The linker flag that goes with `gcSectionsCflags`: GNU ld, gold and lld take
-- `--gc-sections`, and macOS's ld64 takes `-dead_strip`.
export
gcSectionsLinkFlag : Unit -> <IO> String
gcSectionsLinkFlag _ =
  if onDarwin () then "-Wl,-dead_strip" else "-Wl,--gc-sections"

-- Whether the program and the runtime go through one ThinLTO link, so that the runtime's
-- one-line helpers (mdk_alloc, mdk_bit_*, mdk_num_*) are inlined into the program: the extra
-- linker flags (none on Darwin), or `None` for the plain link.  A large program's link takes
-- longer for it, since the program half is one module the backend cannot split.
--
-- A toolchain that cannot do it gets the plain link:
--   * the compiler must be clang (gcc has no -flto=thin);
--   * off Darwin the link needs lld, and only the ld.lld clang itself resolves
--     (`-print-prog-name`), whose bitcode reader matches what clang writes.  Apple's ld64
--     reads ThinLTO bitcode itself (from its documentation; not tried on a Darwin host).
-- MEDAKA_NO_LTO (any non-empty value) forces the plain link, for a consumer that needs a
-- native runtime object: `ld -r` cannot merge bitcode.
--
-- The link, the runtime-object cache and `--emit-rt-obj` all ask here, so they agree on
-- whether the runtime is bitcode.
export
detectLto : String -> <IO> Option (List String)
detectLto cc =
  if envOr "MEDAKA_NO_LTO" "" /= "" then
    None
  else match ccVersionText cc
    Ok out => if contains "clang" out then ltoLinker cc out else None
    -- fail-open-by-design: a compiler that cannot report its version gets the
    -- plain link, which is what it got before ThinLTO existed.
    _ => None

ltoLinker : String -> String -> <IO> Option (List String)
ltoLinker cc version =
  if onDarwin () then
    Some []
  else if lldBeside version then
    Some lldLinkFlags
  else
    lldFlags cc

lldLinkFlags : List String
lldLinkFlags = ["-fuse-ld=lld"]

-- Whether an `ld.lld` stands in the directory the clang of [version] is
-- installed in.  Clang always searches that directory, so it then resolves some
-- `ld.lld`, and `-print-prog-name`, a clang start of about 20 ms, need not ask.
lldBeside : String -> <IO> Bool
lldBeside version = match installedDir version
  Some dir if startsWith "/" dir => isSome (findProgram (joinPath dir "ld.lld"))
  _ => False

lldFlags : String -> <IO> Option (List String)
lldFlags cc = match runCommand cc ["-print-prog-name=ld.lld"]
  Ok (0, out, _) =>
    let path = trimAscii out
    if startsWith "/" path && fileExists path then Some lldLinkFlags else None
  -- fail-open-by-design: no lld is the plain link, not an error.
  _ => None

-- The linker of a link that is not ThinLTO's: the lld beside the clang when
-- there is one, as the ThinLTO link takes it, and else the system's.  The
-- probe of a compiler test is some 190 objects, and lld links it in a quarter
-- of the CPU time GNU ld takes.  Darwin's linker is its own.  MEDAKA_NO_LLD
-- (any non-empty value) keeps the system's.
export
plainLinker : Option (List String) -> String -> <IO> List String
plainLinker (Some _) _ = []
plainLinker None cc = match ccVersionText cc
  Ok out =>
    plainLinkFlags
      (if envOr "MEDAKA_NO_LLD" "" /= "" then SystemLinker else LldWhereBeside)
      (contains "clang" out && lldBeside out)
      onDarwin
  -- fail-open-by-design: a compiler that cannot report its version links as
  -- it did before lld was asked for.
  _ => []

-- Which linker a link that is not ThinLTO's is asked to take.
public export data LinkerChoice = SystemLinker | LldWhereBeside deriving (Eq)

-- `plainLinker`, given which linker is asked for, whether an
-- lld stands beside the clang, and the host's answer on being Darwin, asked
-- only when the first two leave lld.
plainLinkFlags : LinkerChoice -> Bool -> (Unit -> <e> Bool) -> <e> List String
plainLinkFlags choice beside darwin =
  if choice == SystemLinker || not beside || darwin () then [] else lldLinkFlags

-- The compile flag every ThinLTO input takes.
export
ltoCflags : Option (List String) -> List String
ltoCflags None = []
ltoCflags (Some _) = ["-flto=thin"]

export
ltoLinkFlags : Option (List String) -> List String
ltoLinkFlags None = []
ltoLinkFlags (Some linker) = "-flto=thin" :: linker

-- The flags that have an lld ThinLTO link keep what it compiled under
-- [cacheDir], the object cache ("" for none), and read it back.  lld keys an
-- entry on a module's bitcode, on the symbols the link keeps of it and on its
-- own revision, and a link served from entries writes the binary it would
-- have written without them.  Without them every link compiles the runtime's
-- module again beside the program's, so a program built a second time, by
-- this tree or another, costs about a tenth of its first link.  lld prunes
-- the directory itself, by the policy.  A link that is not lld's takes none,
-- and so does a directory with a comma in its path, where `-Wl,` splits.
export
ltoCacheFlags : Option (List String) -> String -> List String
ltoCacheFlags (Some (_ :: _)) cacheDir =
  if cacheDir == "" || contains "," cacheDir then
    []
  else
    [
      "-Wl,--thinlto-cache-dir=\{joinPath cacheDir "thinlto"}",
      "-Wl,--thinlto-cache-policy=prune_after=48h:cache_size_bytes=1g",
    ]
ltoCacheFlags _ _ = []

-- Whether the C compiler answers for its version, asked before a link so that a missing `CC`
-- is named as such and not as a failed link.  A build asks after its emitter has run: a
-- diagnostic about the program comes before a complaint about a tool.  A build that declares a
-- library asks before the library probes (`linkInputsOf`), which run the same compiler.
export
probeClang : String -> <IO> Option Unit
probeClang cc = match ccVersionText cc
  -- fail-open-by-design: any other answer is a missing compiler.
  Ok _ => Some ()
  _ => None

-- The error for a compiler that `probeClang` did not find, with the platform's own install
-- command.
export
clangMissingError : String -> <IO> String
clangMissingError cc =
  if onDarwin () then
    "error: \{cc} not found; install the Xcode Command Line Tools with `xcode-select --install`"
  else
    "error: \{cc} not found; install it with `apt install clang`"

-- What to install, when a failed compile or link says that the system has no C development
-- files (libc's headers, the C start files, libgcc); "" for any other failure.
export
cDevFilesHint : String -> String
cDevFilesHint message =
  if any (sign => contains sign message) missingCDevFiles then
    "\nthis system has no C development files; install them with `apt install build-essential` (Debian, Ubuntu), `dnf install gcc` (Fedora, RHEL) or `xcode-select --install` (macOS)"
  else
    ""

-- clang's words for an absent libc header, then lld's and GNU ld's for the files gcc's package
-- holds.  <setjmp.h> is the first header the runtime includes.
missingCDevFiles : List String
missingCDevFiles = [
  "'setjmp.h' file not found", "cannot open crt", "cannot find crt",
  "library -lgcc", "cannot find -lgcc"
]

-- Optimization level is overridable via MEDAKA_CLANG_OPT (default -O2). The
-- oracle build (test/build_oracles.sh) sets a lower level: those are throwaway
-- test binaries where clang -O2 (~half the per-build wall time) buys little
-- runtime on the small gate fixtures they process.  A single reader so the
-- link path and the `--emit-rt-obj` precompile path can never drift on the opt
-- level (a mismatch would make the prebuilt object subtly incompatible).
export
clangOptFlag : Unit -> <IO> String
clangOptFlag () =
  let optFlagRaw = envOr "MEDAKA_CLANG_OPT" "-O2"
  if optFlagRaw == "" then "-O2" else optFlagRaw

-- Which clang flags a build's link takes.  `BuildNormal` is every build a user
-- asked for; `BuildProbe` is the throwaway binary `medaka test` compiles, runs
-- once and deletes, where -O2 plus ThinLTO is most of the wall time and buys
-- nothing the probe's assertions can observe.
public export data BuildProfile = BuildNormal | BuildProbe

-- (opt flag, whether ThinLTO detection runs) for a profile, given the values of
-- MEDAKA_CLANG_OPT (already defaulted) and MEDAKA_TEST_CLANG_OPT.  Pure so the
-- mapping is unit-testable.  A probe at -O0, whether MEDAKA_TEST_CLANG_OPT is
-- unset, empty or `-O0`, links with no LTO, the only pairing that is cheap: -O0
-- with LTO and -O1 without it each cost several times as much.  A no-LTO link
-- ignores MEDAKA_RT_OBJ, which is ThinLTO bitcode.  A probe at any other level
-- takes it with the normal LTO detection, so `-O2` gives the same link as
-- `BuildNormal`.
profileClang : BuildProfile -> String -> String -> (String, Bool)
profileClang BuildNormal normalOpt _ = (normalOpt, True)
profileClang BuildProbe _ probeOpt =
  if probeOpt == "" || probeOpt == "-O0" then
    ("-O0", False)
  else
    (probeOpt, True)

export
resolveProfile : BuildProfile -> <IO> (String, Bool)
resolveProfile profile =
  profileClang profile (clangOptFlag ()) (envOr "MEDAKA_TEST_CLANG_OPT" "")
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "findProgram" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "startsWith" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersionText" false) (mem "installedDir" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DTypeSig true "buildCc" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "buildCc" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (EApp (EApp (EVar "optionOr") (ELit (LString "clang"))) (EApp (EVar "carriedClang") (EApp (EVar "installedRoot") (ELit LUnit))))))
(DTypeSig false "carriedClang" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "carriedClang" ((PVar "root")) (EApp (EVar "findProgram") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "toolchain/bin")))) (ELit (LString "clang")))))
(DTypeSig true "gccLookupFlags" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gccLookupFlags" ((PVar "cc")) (EIf (EBinOp "==" (EApp (EVar "carriedClang") (EApp (EVar "installedRoot") (ELit LUnit))) (EApp (EVar "Some") (EVar "cc"))) (EApp (EVar "gccLookupFlagsIn") (ELit (LString "/usr/lib/gcc"))) (EListLit)))
(DTypeSig false "gccLookupFlagsIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gccLookupFlagsIn" ((PVar "gccDir")) (EBlock (DoLet false false (PVar "triple") (ELit (LString "aarch64-amazon-linux"))) (DoExpr (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "gccDir")) (EVar "triple"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "--gcc-triple=")) (EApp (EVar "$core.display") (EVar "triple"))) (ELit (LString "")))) (EListLit)))))
(DTypeSig true "onDarwin" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "onDarwin" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "uname"))) (EListLit (ELit (LString "-s")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString "Darwin")))) (arm PWild () (EVar "False"))))
(DTypeSig true "gcSectionsCflags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gcSectionsCflags" () (EListLit (ELit (LString "-ffunction-sections")) (ELit (LString "-fdata-sections"))))
(DTypeSig true "gcSectionsLinkFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "gcSectionsLinkFlag" (PWild) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (ELit (LString "-Wl,-dead_strip")) (ELit (LString "-Wl,--gc-sections"))))
(DTypeSig true "detectLto" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "detectLto" ((PVar "cc")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LTO"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EMatch (EApp (EVar "ccVersionText") (EVar "cc")) (arm (PCon "Ok" (PVar "out")) () (EIf (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EApp (EVar "ltoLinker") (EVar "cc")) (EVar "out")) (EVar "None"))) (arm PWild () (EVar "None")))))
(DTypeSig false "ltoLinker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ltoLinker" ((PVar "cc") (PVar "version")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EApp (EVar "Some") (EListLit)) (EIf (EApp (EVar "lldBeside") (EVar "version")) (EApp (EVar "Some") (EVar "lldLinkFlags")) (EApp (EVar "lldFlags") (EVar "cc")))))
(DTypeSig false "lldLinkFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lldLinkFlags" () (EListLit (ELit (LString "-fuse-ld=lld"))))
(DTypeSig false "lldBeside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "lldBeside" ((PVar "version")) (EMatch (EApp (EVar "installedDir") (EVar "version")) (arm (PCon "Some" (PVar "dir")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")))) (EApp (EVar "isSome") (EApp (EVar "findProgram") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "ld.lld")))))) (arm PWild () (EVar "False"))))
(DTypeSig false "lldFlags" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lldFlags" ((PVar "cc")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "-print-prog-name=ld.lld")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "Some") (EVar "lldLinkFlags")) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "plainLinker" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "plainLinker" ((PCon "Some" PWild) PWild) (EListLit))
(DFunDef false "plainLinker" ((PCon "None") (PVar "cc")) (EMatch (EApp (EVar "ccVersionText") (EVar "cc")) (arm (PCon "Ok" (PVar "out")) () (EApp (EApp (EApp (EVar "plainLinkFlags") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LLD"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "SystemLinker") (EVar "LldWhereBeside"))) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EVar "lldBeside") (EVar "out")))) (EVar "onDarwin"))) (arm PWild () (EListLit))))
(DData Public "LinkerChoice" () ((variant "SystemLinker" (ConPos)) (variant "LldWhereBeside" (ConPos))) ())
(DImpl true "Eq" ((TyCon "LinkerChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SystemLinker") (PCon "SystemLinker")) () (EVar "True")) (arm (PTuple (PCon "LldWhereBeside") (PCon "LldWhereBeside")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "plainLinkFlags" (TyFun (TyCon "LinkerChoice") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Bool"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "plainLinkFlags" ((PVar "choice") (PVar "beside") (PVar "darwin")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "choice") (EVar "SystemLinker")) (EApp (EVar "not") (EVar "beside"))) (EApp (EVar "darwin") (ELit LUnit))) (EListLit) (EVar "lldLinkFlags")))
(DTypeSig true "ltoCflags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoCflags" ((PCon "None")) (EListLit))
(DFunDef false "ltoCflags" ((PCon "Some" PWild)) (EListLit (ELit (LString "-flto=thin"))))
(DTypeSig true "ltoLinkFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoLinkFlags" ((PCon "None")) (EListLit))
(DFunDef false "ltoLinkFlags" ((PCon "Some" (PVar "linker"))) (EBinOp "::" (ELit (LString "-flto=thin")) (EVar "linker")))
(DTypeSig true "ltoCacheFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ltoCacheFlags" ((PCon "Some" (PCons PWild PWild)) (PVar "cacheDir")) (EIf (EBinOp "||" (EBinOp "==" (EVar "cacheDir") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString ","))) (EVar "cacheDir"))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-Wl,--thinlto-cache-dir=")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinPath") (EVar "cacheDir")) (ELit (LString "thinlto"))))) (ELit (LString ""))) (ELit (LString "-Wl,--thinlto-cache-policy=prune_after=48h:cache_size_bytes=1g")))))
(DFunDef false "ltoCacheFlags" (PWild PWild) (EListLit))
(DTypeSig true "probeClang" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeClang" ((PVar "cc")) (EMatch (EApp (EVar "ccVersionText") (EVar "cc")) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (ELit LUnit))) (arm PWild () (EVar "None"))))
(DTypeSig true "clangMissingError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangMissingError" ((PVar "cc")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install the Xcode Command Line Tools with `xcode-select --install`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install it with `apt install clang`")))))
(DTypeSig true "cDevFilesHint" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cDevFilesHint" ((PVar "message")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "sign")) (EApp (EApp (EVar "contains") (EVar "sign")) (EVar "message")))) (EVar "missingCDevFiles")) (ELit (LString "\nthis system has no C development files; install them with `apt install build-essential` (Debian, Ubuntu), `dnf install gcc` (Fedora, RHEL) or `xcode-select --install` (macOS)")) (ELit (LString ""))))
(DTypeSig false "missingCDevFiles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "missingCDevFiles" () (EListLit (ELit (LString "'setjmp.h' file not found")) (ELit (LString "cannot open crt")) (ELit (LString "cannot find crt")) (ELit (LString "library -lgcc")) (ELit (LString "cannot find -lgcc"))))
(DTypeSig true "clangOptFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangOptFlag" ((PLit LUnit)) (EBlock (DoLet false false (PVar "optFlagRaw") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_CLANG_OPT"))) (ELit (LString "-O2")))) (DoExpr (EIf (EBinOp "==" (EVar "optFlagRaw") (ELit (LString ""))) (ELit (LString "-O2")) (EVar "optFlagRaw")))))
(DData Public "BuildProfile" () ((variant "BuildNormal" (ConPos)) (variant "BuildProbe" (ConPos))) ())
(DTypeSig false "profileClang" (TyFun (TyCon "BuildProfile") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "profileClang" ((PCon "BuildNormal") (PVar "normalOpt") PWild) (ETuple (EVar "normalOpt") (EVar "True")))
(DFunDef false "profileClang" ((PCon "BuildProbe") PWild (PVar "probeOpt")) (EIf (EBinOp "||" (EBinOp "==" (EVar "probeOpt") (ELit (LString ""))) (EBinOp "==" (EVar "probeOpt") (ELit (LString "-O0")))) (ETuple (ELit (LString "-O0")) (EVar "False")) (ETuple (EVar "probeOpt") (EVar "True"))))
(DTypeSig true "resolveProfile" (TyFun (TyCon "BuildProfile") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool")))))
(DFunDef false "resolveProfile" ((PVar "profile")) (EApp (EApp (EApp (EVar "profileClang") (EVar "profile")) (EApp (EVar "clangOptFlag") (ELit LUnit))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_CLANG_OPT"))) (ELit (LString "")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "findProgram" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "startsWith" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("driver" "cc_version") ((mem "ccVersionText" false) (mem "installedDir" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "installedRoot" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DTypeSig true "buildCc" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "buildCc" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "CC"))) (EApp (EApp (EVar "optionOr") (ELit (LString "clang"))) (EApp (EVar "carriedClang") (EApp (EVar "installedRoot") (ELit LUnit))))))
(DTypeSig false "carriedClang" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "carriedClang" ((PVar "root")) (EApp (EVar "findProgram") (EApp (EApp (EVar "joinPath") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "toolchain/bin")))) (ELit (LString "clang")))))
(DTypeSig true "gccLookupFlags" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gccLookupFlags" ((PVar "cc")) (EIf (EBinOp "==" (EApp (EVar "carriedClang") (EApp (EVar "installedRoot") (ELit LUnit))) (EApp (EVar "Some") (EVar "cc"))) (EApp (EVar "gccLookupFlagsIn") (ELit (LString "/usr/lib/gcc"))) (EListLit)))
(DTypeSig false "gccLookupFlagsIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "gccLookupFlagsIn" ((PVar "gccDir")) (EBlock (DoLet false false (PVar "triple") (ELit (LString "aarch64-amazon-linux"))) (DoExpr (EIf (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "gccDir")) (EVar "triple"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "--gcc-triple=")) (EApp (EVar "$core.display") (EVar "triple"))) (ELit (LString "")))) (EListLit)))))
(DTypeSig true "onDarwin" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "onDarwin" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "uname"))) (EListLit (ELit (LString "-s")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString "Darwin")))) (arm PWild () (EVar "False"))))
(DTypeSig true "gcSectionsCflags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gcSectionsCflags" () (EListLit (ELit (LString "-ffunction-sections")) (ELit (LString "-fdata-sections"))))
(DTypeSig true "gcSectionsLinkFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "gcSectionsLinkFlag" (PWild) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (ELit (LString "-Wl,-dead_strip")) (ELit (LString "-Wl,--gc-sections"))))
(DTypeSig true "detectLto" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "detectLto" ((PVar "cc")) (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LTO"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "None") (EMatch (EApp (EVar "ccVersionText") (EVar "cc")) (arm (PCon "Ok" (PVar "out")) () (EIf (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EApp (EVar "ltoLinker") (EVar "cc")) (EVar "out")) (EVar "None"))) (arm PWild () (EVar "None")))))
(DTypeSig false "ltoLinker" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ltoLinker" ((PVar "cc") (PVar "version")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EApp (EVar "Some") (EListLit)) (EIf (EApp (EVar "lldBeside") (EVar "version")) (EApp (EVar "Some") (EVar "lldLinkFlags")) (EApp (EVar "lldFlags") (EVar "cc")))))
(DTypeSig false "lldLinkFlags" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "lldLinkFlags" () (EListLit (ELit (LString "-fuse-ld=lld"))))
(DTypeSig false "lldBeside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "lldBeside" ((PVar "version")) (EMatch (EApp (EVar "installedDir") (EVar "version")) (arm (PCon "Some" (PVar "dir")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")))) (EApp (EVar "isSome") (EApp (EVar "findProgram") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "ld.lld")))))) (arm PWild () (EVar "False"))))
(DTypeSig false "lldFlags" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "lldFlags" ((PVar "cc")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "-print-prog-name=ld.lld")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "Some") (EVar "lldLinkFlags")) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "plainLinker" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "plainLinker" ((PCon "Some" PWild) PWild) (EListLit))
(DFunDef false "plainLinker" ((PCon "None") (PVar "cc")) (EMatch (EApp (EVar "ccVersionText") (EVar "cc")) (arm (PCon "Ok" (PVar "out")) () (EApp (EApp (EApp (EVar "plainLinkFlags") (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_NO_LLD"))) (ELit (LString ""))) (ELit (LString ""))) (EVar "SystemLinker") (EVar "LldWhereBeside"))) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "clang"))) (EVar "out")) (EApp (EVar "lldBeside") (EVar "out")))) (EVar "onDarwin"))) (arm PWild () (EListLit))))
(DData Public "LinkerChoice" () ((variant "SystemLinker" (ConPos)) (variant "LldWhereBeside" (ConPos))) ())
(DImpl true "Eq" ((TyCon "LinkerChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SystemLinker") (PCon "SystemLinker")) () (EVar "True")) (arm (PTuple (PCon "LldWhereBeside") (PCon "LldWhereBeside")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "plainLinkFlags" (TyFun (TyCon "LinkerChoice") (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "Bool"))) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "plainLinkFlags" ((PVar "choice") (PVar "beside") (PVar "darwin")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "choice") (EVar "SystemLinker")) (EApp (EVar "not") (EVar "beside"))) (EApp (EVar "darwin") (ELit LUnit))) (EListLit) (EVar "lldLinkFlags")))
(DTypeSig true "ltoCflags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoCflags" ((PCon "None")) (EListLit))
(DFunDef false "ltoCflags" ((PCon "Some" PWild)) (EListLit (ELit (LString "-flto=thin"))))
(DTypeSig true "ltoLinkFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ltoLinkFlags" ((PCon "None")) (EListLit))
(DFunDef false "ltoLinkFlags" ((PCon "Some" (PVar "linker"))) (EBinOp "::" (ELit (LString "-flto=thin")) (EVar "linker")))
(DTypeSig true "ltoCacheFlags" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ltoCacheFlags" ((PCon "Some" (PCons PWild PWild)) (PVar "cacheDir")) (EIf (EBinOp "||" (EBinOp "==" (EVar "cacheDir") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString ","))) (EVar "cacheDir"))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "-Wl,--thinlto-cache-dir=")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinPath") (EVar "cacheDir")) (ELit (LString "thinlto"))))) (ELit (LString ""))) (ELit (LString "-Wl,--thinlto-cache-policy=prune_after=48h:cache_size_bytes=1g")))))
(DFunDef false "ltoCacheFlags" (PWild PWild) (EListLit))
(DTypeSig true "probeClang" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Unit")))))
(DFunDef false "probeClang" ((PVar "cc")) (EMatch (EApp (EVar "ccVersionText") (EVar "cc")) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (ELit LUnit))) (arm PWild () (EVar "None"))))
(DTypeSig true "clangMissingError" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangMissingError" ((PVar "cc")) (EIf (EApp (EVar "onDarwin") (ELit LUnit)) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install the Xcode Command Line Tools with `xcode-select --install`"))) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " not found; install it with `apt install clang`")))))
(DTypeSig true "cDevFilesHint" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cDevFilesHint" ((PVar "message")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "sign")) (EApp (EApp (EVar "contains") (EVar "sign")) (EVar "message")))) (EVar "missingCDevFiles")) (ELit (LString "\nthis system has no C development files; install them with `apt install build-essential` (Debian, Ubuntu), `dnf install gcc` (Fedora, RHEL) or `xcode-select --install` (macOS)")) (ELit (LString ""))))
(DTypeSig false "missingCDevFiles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "missingCDevFiles" () (EListLit (ELit (LString "'setjmp.h' file not found")) (ELit (LString "cannot open crt")) (ELit (LString "cannot find crt")) (ELit (LString "library -lgcc")) (ELit (LString "cannot find -lgcc"))))
(DTypeSig true "clangOptFlag" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "clangOptFlag" ((PLit LUnit)) (EBlock (DoLet false false (PVar "optFlagRaw") (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_CLANG_OPT"))) (ELit (LString "-O2")))) (DoExpr (EIf (EBinOp "==" (EVar "optFlagRaw") (ELit (LString ""))) (ELit (LString "-O2")) (EVar "optFlagRaw")))))
(DData Public "BuildProfile" () ((variant "BuildNormal" (ConPos)) (variant "BuildProbe" (ConPos))) ())
(DTypeSig false "profileClang" (TyFun (TyCon "BuildProfile") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "profileClang" ((PCon "BuildNormal") (PVar "normalOpt") PWild) (ETuple (EVar "normalOpt") (EVar "True")))
(DFunDef false "profileClang" ((PCon "BuildProbe") PWild (PVar "probeOpt")) (EIf (EBinOp "||" (EBinOp "==" (EVar "probeOpt") (ELit (LString ""))) (EBinOp "==" (EVar "probeOpt") (ELit (LString "-O0")))) (ETuple (ELit (LString "-O0")) (EVar "False")) (ETuple (EVar "probeOpt") (EVar "True"))))
(DTypeSig true "resolveProfile" (TyFun (TyCon "BuildProfile") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool")))))
(DFunDef false "resolveProfile" ((PVar "profile")) (EApp (EApp (EApp (EVar "profileClang") (EVar "profile")) (EApp (EVar "clangOptFlag") (ELit LUnit))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_TEST_CLANG_OPT"))) (ELit (LString "")))))
