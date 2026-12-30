# META
source_lines=189
stages=DESUGAR,MARK
# SOURCE
-- A build's private scratch directory: where it is made, how it is removed, and the sweep
-- of the ones a killed build left.

import driver.build_report.{BuildReport(..), buildErr}
import support.util.{envOr}
import string.{split, startsWith, trimAscii}
import io.{runCommandOk}
import support.path.{joinPath, canonicalOrSelf}

-- A new scratch directory for this process.  Every temporary file of a build lies in one,
-- made by `mktemp -d` and removed before the driver returns.  No name derived from the build
-- is safe instead: two builds may have the same output's base name in different directories,
-- or the same output path, and each would then link the other's IR into a binary that runs.
-- The six-X template is accepted by both GNU and BSD `mktemp`.
export
makeTempDir : Unit -> <IO> Result String String
makeTempDir _ =
  let candidates =
    scratchCandidatesFrom
      (envOr "TMPDIR" "")
      (envOr "MEDAKA_SCRATCH" defaultScratchRoot)
  match firstScratchDir candidates
    Ok dir => Ok dir
    Err e => Err (trimAscii e)

-- Returns the first candidate root that yields a directory.  When every
-- candidate fails, the error names each one.
firstScratchDir : List String -> <IO> Result String String
firstScratchDir [] = Err "no scratch directory candidate"
firstScratchDir [root] = makeScratchIn root
firstScratchDir (root :: rest) = match makeScratchIn root
  Ok dir => Ok dir
  Err e => match firstScratchDir rest
    Ok dir => Ok dir
    Err e2 => Err "\{e}; \{e2}"

-- [dir] as an absolute path, whatever `TMPDIR` spelled.  A diagnostic names a
-- file of the scratch directory without a leading `./` (`displayPath`), and a
-- probe's caller looks for the spelling it wrote.
rootedDir : String -> <IO> String
rootedDir dir = if startsWith "/" dir then dir else canonicalOrSelf dir

-- A root that exists and can be written to takes the directory at once; any
-- other is made first, or refused by name.
makeScratchIn : String -> <IO> Result String String
makeScratchIn root = match scratchDirIn root
  Ok dir => Ok dir
  Err _ => makeRootedScratch root

-- `mkdir -p` alone succeeds on a directory the user cannot write to, so the
-- write test is part of the same probe.
makeRootedScratch : String -> <IO> Result String String
makeRootedScratch root = match runCommand "sh" [
  "-c",
  "mkdir -p \"$1\" 2>/dev/null && test -w \"$1\" || { echo \"cannot use scratch root $1\" >&2; exit 1; }",
  "sh",
  root,
]
  Err e => Err e
  Ok (0, _, _) => scratchDirIn root
  Ok (_, _, err) => Err (trimAscii err)

scratchDirIn : String -> <IO> Result String String
scratchDirIn root = do
  (out, _) <- runCommandOk "mktemp" [
    "-d",
    joinPath root "medaka_build_XXXXXX",
  ]
  let dir = trimAscii out
  if dir == "" then Err "mktemp -d printed no path" else Ok (rootedDir dir)

-- `mktemp -d` ignores TMPDIR once its template names a directory, so the root
-- is spelled into the template.  Mirrors test/lib_scratch.sh's routing.
export
defaultScratchRoot : String
defaultScratchRoot = "/var/tmp/medaka-scratch"

-- `/tmp` spelled with or without its trailing slash is the same RAM-backed
-- directory and routes the same way.
isTmpRoot : String -> Bool
isTmpRoot dir = dir == "/tmp" || dir == "/tmp/"

-- An explicit TMPDIR other than /tmp is the user's choice and gets no fallback:
-- an unusable one fails the build rather than landing on the RAM-backed /tmp.
isExplicitScratch : String -> Bool
isExplicitScratch tmpdir = tmpdir /= "" && not (isTmpRoot tmpdir)

scratchCandidatesFrom : String -> String -> List String
scratchCandidatesFrom tmpdir scratch =
  if isExplicitScratch tmpdir then [tmpdir] else [scratch, "/tmp"]

-- Runs [build] in a new scratch directory and removes the directory after, whatever the
-- outcome.
export
withBuildScratch : (String -> <IO> Result BuildReport BuildReport) ->
  <IO> Result BuildReport BuildReport
withBuildScratch build = match makeTempDir ()
  Err e =>
    buildErr "error: could not create a scratch directory for the build: \{e}"
  Ok tmpDir =>
    let res = build tmpDir
    cleanupTempDir tmpDir
    res

-- Best-effort removal of every entry the build staged in the scratch dir: the
-- flat files, and the directories a native probe stages (its shim package).
removeEntries : String -> List String -> <IO> Unit
removeEntries _ [] = ()
removeEntries dir (n :: rest) =
  removeEntry dir n
  removeEntries dir rest

-- One staged entry.  `removeFile` unlinks a file or a symbolic link itself and
-- refuses a directory, so only a refused entry can be one, and it is entered
-- (`cleanupTempDir`, the recursion) only when its real path is directly under
-- `dir`'s own: a link whose unlink failed resolves elsewhere and is left, so the
-- teardown never leaves the scratch dir.
removeEntry : String -> String -> <IO> Unit
removeEntry dir n =
  let path = joinPath dir n
  match removeFile path
    Ok _ => ()
    Err _ =>
      if canonicalOrSelf path == joinPath (canonicalOrSelf dir) n then
        cleanupTempDir path

-- Tear the scratch dir down, its subdirectories with it, so a build leaks nothing into the
-- scratch root.  Every Result is discarded on purpose: a cleanup failure must never fail an
-- otherwise-good build.
export
cleanupTempDir : String -> <IO> Unit
cleanupTempDir dir = match listDir dir
  Err _ => ()
  Ok entries =>
    removeEntries dir entries
    bestEffort
      "removing the emptied scratch dir at teardown; a leftover dir is swept by the next build's startup sweep"
      (removeDir dir)

-- Removes the scratch directories that killed builds left: one that ends normally removes its
-- own (`cleanupTempDir`), and no trap covers SIGKILL.  Every build calls this before it makes
-- its own.
--
-- A directory is removed only when nothing in the last six hours changed it, which no build
-- outlasts, so a build under way beside this one never loses its files.  `find -mmin` is in
-- both GNU and BSD find.  `find` is handed the `medaka_build_*` entries alone, and not run when
-- there are none: it stats all it is given, and a scratch root other tools share can hold tens
-- of thousands of entries.
--
-- A sweep that fails is ignored: it must not fail a build.
export
sweepStaleTempDirs : Unit -> <IO> Unit
sweepStaleTempDirs _ =
  sweepEachRoot
    (sweepRootsFrom
      (envOr "TMPDIR" "")
      (envOr "MEDAKA_SCRATCH" defaultScratchRoot))

-- Every root a build may have staged under, and /tmp.
sweepRootsFrom : String -> String -> List String
sweepRootsFrom tmpdir scratch =
  if isExplicitScratch tmpdir then [tmpdir, "/tmp"] else [scratch, "/tmp"]

sweepEachRoot : List String -> <IO> Unit
sweepEachRoot [] = ()
sweepEachRoot (r :: rest) =
  sweepRoot r
  sweepEachRoot rest

-- `find` without `-H`: a `medaka_build_*` symlink is not a directory to it,
-- so the sweep never follows one out of the root.
sweepRoot : String -> <IO> Unit
sweepRoot root = match listDir root
  Err _ => ()
  Ok names => match filter (startsWith "medaka_build_") names
    [] => ()
    built =>
      let findArgs =
        map (joinPath root) built
          ++ ["-maxdepth", "0", "-type", "d", "-mmin", "+360"]
      match runCommand "find" findArgs
        Ok (_, out, _) => sweepEachStale (filter (/= "") (split "\n" out))
        Err _ => ()

sweepEachStale : List String -> <IO> Unit
sweepEachStale [] = ()
sweepEachStale (d :: rest) =
  cleanupTempDir d
  sweepEachStale rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DTypeSig true "makeTempDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeTempDir" (PWild) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "scratchCandidatesFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))) (DoExpr (EMatch (EApp (EVar "firstScratchDir") (EVar "candidates")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "e"))))))))
(DTypeSig false "firstScratchDir" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "firstScratchDir" ((PList)) (EApp (EVar "Err") (ELit (LString "no scratch directory candidate"))))
(DFunDef false "firstScratchDir" ((PList (PVar "root"))) (EApp (EVar "makeScratchIn") (EVar "root")))
(DFunDef false "firstScratchDir" ((PCons (PVar "root") (PVar "rest"))) (EMatch (EApp (EVar "makeScratchIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "firstScratchDir") (EVar "rest")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e2")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "e2"))) (ELit (LString "")))))))))
(DTypeSig false "rootedDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "rootedDir" ((PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EVar "dir") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))
(DTypeSig false "makeScratchIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeScratchIn" ((PVar "root")) (EMatch (EApp (EVar "scratchDirIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" PWild) () (EApp (EVar "makeRootedScratch") (EVar "root")))))
(DTypeSig false "makeRootedScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeRootedScratch" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "mkdir -p \"$1\" 2>/dev/null && test -w \"$1\" || { echo \"cannot use scratch root $1\" >&2; exit 1; }")) (ELit (LString "sh")) (EVar "root"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "scratchDirIn") (EVar "root"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err"))))))
(DTypeSig false "scratchDirIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "scratchDirIn" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka_build_XXXXXX")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "out") PWild) () (ELet false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "mktemp -d printed no path"))) (EApp (EVar "Ok") (EApp (EVar "rootedDir") (EVar "dir"))))))))))
(DTypeSig true "defaultScratchRoot" (TyCon "String"))
(DFunDef false "defaultScratchRoot" () (ELit (LString "/var/tmp/medaka-scratch")))
(DTypeSig false "isTmpRoot" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTmpRoot" ((PVar "dir")) (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString "/tmp"))) (EBinOp "==" (EVar "dir") (ELit (LString "/tmp/")))))
(DTypeSig false "isExplicitScratch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isExplicitScratch" ((PVar "tmpdir")) (EBinOp "&&" (EBinOp "/=" (EVar "tmpdir") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isTmpRoot") (EVar "tmpdir")))))
(DTypeSig false "scratchCandidatesFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scratchCandidatesFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir")) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig true "withBuildScratch" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withBuildScratch" ((PVar "build")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the build: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EVar "build") (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "removeEntry") (EVar "dir")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))
(DTypeSig false "removeEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntry" ((PVar "dir") (PVar "n")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "n"))) (DoExpr (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EVar "n"))) (EApp (EVar "cleanupTempDir") (EVar "path")) (ELit LUnit)))))))
(DTypeSig true "cleanupTempDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "cleanupTempDir" ((PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "entries")) () (EBlock (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the emptied scratch dir at teardown; a leftover dir is swept by the next build's startup sweep"))) (EApp (EVar "removeDir") (EVar "dir"))))))))
(DTypeSig true "sweepStaleTempDirs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleTempDirs" (PWild) (EApp (EVar "sweepEachRoot") (EApp (EApp (EVar "sweepRootsFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))))
(DTypeSig false "sweepRootsFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sweepRootsFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir") (ELit (LString "/tmp"))) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig false "sweepEachRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachRoot" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachRoot" ((PCons (PVar "r") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "sweepRoot") (EVar "r"))) (DoExpr (EApp (EVar "sweepEachRoot") (EVar "rest")))))
(DTypeSig false "sweepRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepRoot" ((PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "startsWith") (ELit (LString "medaka_build_")))) (EVar "names")) (arm (PList) () (ELit LUnit)) (arm (PVar "built") () (EBlock (DoLet false false (PVar "findArgs") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "joinPath") (EVar "root"))) (EVar "built")) (EListLit (ELit (LString "-maxdepth")) (ELit (LString "0")) (ELit (LString "-type")) (ELit (LString "d")) (ELit (LString "-mmin")) (ELit (LString "+360"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "sweepEachStale") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "out"))))) (arm (PCon "Err" PWild) () (ELit LUnit))))))))))
(DTypeSig false "sweepEachStale" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachStale" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachStale" ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "cleanupTempDir") (EVar "d"))) (DoExpr (EApp (EVar "sweepEachStale") (EVar "rest")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_report") ((mem "BuildReport" true) (mem "buildErr" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DTypeSig true "makeTempDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeTempDir" (PWild) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EVar "scratchCandidatesFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))) (DoExpr (EMatch (EApp (EVar "firstScratchDir") (EVar "candidates")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "e"))))))))
(DTypeSig false "firstScratchDir" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "firstScratchDir" ((PList)) (EApp (EVar "Err") (ELit (LString "no scratch directory candidate"))))
(DFunDef false "firstScratchDir" ((PList (PVar "root"))) (EApp (EVar "makeScratchIn") (EVar "root")))
(DFunDef false "firstScratchDir" ((PCons (PVar "root") (PVar "rest"))) (EMatch (EApp (EVar "makeScratchIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "firstScratchDir") (EVar "rest")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e2")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "e2"))) (ELit (LString "")))))))))
(DTypeSig false "rootedDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "rootedDir" ((PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EVar "dir") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))
(DTypeSig false "makeScratchIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeScratchIn" ((PVar "root")) (EMatch (EApp (EVar "scratchDirIn") (EVar "root")) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" PWild) () (EApp (EVar "makeRootedScratch") (EVar "root")))))
(DTypeSig false "makeRootedScratch" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "makeRootedScratch" ((PVar "root")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "mkdir -p \"$1\" 2>/dev/null && test -w \"$1\" || { echo \"cannot use scratch root $1\" >&2; exit 1; }")) (ELit (LString "sh")) (EVar "root"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "scratchDirIn") (EVar "root"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err"))))))
(DTypeSig false "scratchDirIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "scratchDirIn" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommandOk") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "medaka_build_XXXXXX")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "out") PWild) () (ELet false (PVar "dir") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EApp (EVar "Err") (ELit (LString "mktemp -d printed no path"))) (EApp (EVar "Ok") (EApp (EVar "rootedDir") (EVar "dir"))))))))))
(DTypeSig true "defaultScratchRoot" (TyCon "String"))
(DFunDef false "defaultScratchRoot" () (ELit (LString "/var/tmp/medaka-scratch")))
(DTypeSig false "isTmpRoot" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTmpRoot" ((PVar "dir")) (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString "/tmp"))) (EBinOp "==" (EVar "dir") (ELit (LString "/tmp/")))))
(DTypeSig false "isExplicitScratch" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isExplicitScratch" ((PVar "tmpdir")) (EBinOp "&&" (EBinOp "/=" (EVar "tmpdir") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isTmpRoot") (EVar "tmpdir")))))
(DTypeSig false "scratchCandidatesFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "scratchCandidatesFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir")) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig true "withBuildScratch" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withBuildScratch" ((PVar "build")) (EMatch (EApp (EVar "makeTempDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "buildErr") (EBinOp "++" (EBinOp "++" (ELit (LString "error: could not create a scratch directory for the build: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "tmpDir")) () (EBlock (DoLet false false (PVar "res") (EApp (EVar "build") (EVar "tmpDir"))) (DoExpr (EApp (EVar "cleanupTempDir") (EVar "tmpDir"))) (DoExpr (EVar "res"))))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntries" (PWild (PList)) (ELit LUnit))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "removeEntry") (EVar "dir")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))
(DTypeSig false "removeEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "removeEntry" ((PVar "dir") (PVar "n")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "n"))) (DoExpr (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EVar "n"))) (EApp (EVar "cleanupTempDir") (EVar "path")) (ELit LUnit)))))))
(DTypeSig true "cleanupTempDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "cleanupTempDir" ((PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "entries")) () (EBlock (DoExpr (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the emptied scratch dir at teardown; a leftover dir is swept by the next build's startup sweep"))) (EApp (EVar "removeDir") (EVar "dir"))))))))
(DTypeSig true "sweepStaleTempDirs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepStaleTempDirs" (PWild) (EApp (EVar "sweepEachRoot") (EApp (EApp (EVar "sweepRootsFrom") (EApp (EApp (EVar "envOr") (ELit (LString "TMPDIR"))) (ELit (LString "")))) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_SCRATCH"))) (EVar "defaultScratchRoot")))))
(DTypeSig false "sweepRootsFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "sweepRootsFrom" ((PVar "tmpdir") (PVar "scratch")) (EIf (EApp (EVar "isExplicitScratch") (EVar "tmpdir")) (EListLit (EVar "tmpdir") (ELit (LString "/tmp"))) (EListLit (EVar "scratch") (ELit (LString "/tmp")))))
(DTypeSig false "sweepEachRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachRoot" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachRoot" ((PCons (PVar "r") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "sweepRoot") (EVar "r"))) (DoExpr (EApp (EVar "sweepEachRoot") (EVar "rest")))))
(DTypeSig false "sweepRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepRoot" ((PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" PWild) () (ELit LUnit)) (arm (PCon "Ok" (PVar "names")) () (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EVar "startsWith") (ELit (LString "medaka_build_")))) (EVar "names")) (arm (PList) () (ELit LUnit)) (arm (PVar "built") () (EBlock (DoLet false false (PVar "findArgs") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "joinPath") (EVar "root"))) (EVar "built")) (EListLit (ELit (LString "-maxdepth")) (ELit (LString "0")) (ELit (LString "-type")) (ELit (LString "d")) (ELit (LString "-mmin")) (ELit (LString "+360"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "find"))) (EVar "findArgs")) (arm (PCon "Ok" (PTuple PWild (PVar "out") PWild)) () (EApp (EVar "sweepEachStale") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "out"))))) (arm (PCon "Err" PWild) () (ELit LUnit))))))))))
(DTypeSig false "sweepEachStale" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "sweepEachStale" ((PList)) (ELit LUnit))
(DFunDef false "sweepEachStale" ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "cleanupTempDir") (EVar "d"))) (DoExpr (EApp (EVar "sweepEachStale") (EVar "rest")))))
