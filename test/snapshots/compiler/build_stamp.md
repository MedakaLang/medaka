# META
source_lines=94
stages=DESUGAR,MARK
# SOURCE
-- The provenance a binary carries under `--stamp-build`, as an object to link.

import driver.clang_flags.{gcSectionsCflags, clangOptFlag}
import driver.build_output.{couldNotWrite}
import support.util.{gitAsksOnly}
import string.{contains, trimAscii}
import io.{runCommandOk}
import support.path.{joinPath}

-- An object holding the three strings that `buildFingerprint`, `buildCommit` and `buildDate`
-- read, for a build under `--stamp-build`.  runtime/medaka_rt.c defines them weak and empty, so
-- a binary that links no such object reads "".  They are a source of their own because they
-- change with every build and medaka_rt.c, whose object is cached, does not; and the object is
-- compiled without -flto for the same reason, outside the ThinLTO unit.
--
-- A stamp that was asked for and cannot be made is an error: a binary silently left unstamped
-- is the one wrong answer.
export
provenanceObject : String -> String -> String -> <IO> Result String String
provenanceObject cc tmpDir projRoot =
  let provC = joinPath tmpDir "provenance.c"
  let provO = joinPath tmpDir "provenance.o"
  match writeFile provC (provenanceSource projRoot)
    Err e => Err (couldNotWrite "the build-provenance source" e)
    Ok _ =>
      -- Compiled with clangLink's own opt level and section flags, so the
      -- object cannot be built under flags the link does not expect — the same
      -- discipline emitRtObj and emitPreludeObj follow.
      let ccArgs =
        [clangOptFlag (), "-c"] ++ gcSectionsCflags ++ [provC, "-o", provO]
      match runCommandOk cc ccArgs
        Err e => Err "error: compiling the build-provenance stamp failed\n\{e}"
        Ok _ => Ok provO

-- The three stamped strings as the C translation unit that overrides the weak
-- definitions.  `fingerprint` is THIS compiler's own stamp, passed straight
-- through: `buildFingerprint`'s contract is "compiler-source fingerprint this
-- binary was built from", and for a `medaka build` output that is exactly the
-- fingerprint of the medaka that built it — which is what pairs the binary with
-- a `medaka --version` during triage.  `commit` and `date` describe the USER's
-- project and the build, the two fields that answer "which revision of my
-- program is this".
provenanceSource : String -> <IO> String
provenanceSource projRoot =
  let fingerprint = stampSafe (buildFingerprint ())
  let commit = stampSafe (stampCommit projRoot)
  let date = stampSafe (stampDate ())
  stringConcat [
    "const char mdk_build_fingerprint_str[] = \"", fingerprint, "\";\n",
    "const char mdk_build_commit_str[] = \"", commit, "\";\n",
    "const char mdk_build_date_str[] = \"", date, "\";\n"
  ]

-- A stamp value is a hex digest, a short commit hash, or a YYYY-MM-DD date, so
-- none of them can carry a quote, a backslash or a newline.  One that somehow
-- does is dropped rather than escaped: an empty stamp is a documented outcome
-- of every one of these fields, whereas a C source this function had to escape
-- correctly is a second parser nobody asked for.
stampSafe : String -> String
stampSafe s =
  if contains "\"" s || contains "\\" s || contains "\n" s then "" else s

-- `git rev-parse --short HEAD` in the project's own tree, carrying the `-dirty`
-- suffix ./medaka's own stamp carries: a modified tree otherwise reports a
-- clean commit, which is backwards for a field whose only purpose is triaging a
-- deployed binary.  "" when git is missing or the directory is no repository —
-- `buildCommit`'s contract already reads "" for a `.git`-less tree.
stampCommit : String -> <IO> String
stampCommit projRoot =
  let asked = gitAsksOnly ++ ["-C", projRoot, "rev-parse", "--short", "HEAD"]
  match runCommand "git" asked
    Ok (0, out, _) =>
      let short = trimAscii out
      if short == "" then "" else short ++ stampDirtySuffix projRoot
    -- fail-open-by-design: no git, no repository, or a detached/empty HEAD all
    -- mean the same thing here — this build has no commit to name.
    _ => ""

-- Only a SUCCESSFUL, empty `git status --porcelain` earns a clean commit,
-- matching test/build_native_medaka.sh's `[ -n "$(... 2>/dev/null)" ]` test
-- byte for byte so that `-dirty` means one thing across the whole tree.
stampDirtySuffix : String -> <IO> String
stampDirtySuffix projRoot =
  let asked = gitAsksOnly ++ ["-C", projRoot, "status", "--porcelain"]
  match runCommand "git" asked
    Ok (0, out, _) => if trimAscii out == "" then "" else "-dirty"
    _ => ""

-- UTC build date: the same command and format build_native_medaka.sh stamps,
-- and identical on GNU and BSD `date`.
stampDate : Unit -> <IO> String
stampDate _ = match runCommand "date" ["-u", "+%Y-%m-%d"]
  Ok (0, out, _) => trimAscii out
  _ => ""
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "gcSectionsCflags" false) (mem "clangOptFlag" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "couldNotWrite" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DTypeSig true "provenanceObject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "provenanceObject" ((PVar "cc") (PVar "tmpDir") (PVar "projRoot")) (EBlock (DoLet false false (PVar "provC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.c")))) (DoLet false false (PVar "provO") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.o")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "provC")) (EApp (EVar "provenanceSource") (EVar "projRoot"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the build-provenance source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "clangOptFlag") (ELit LUnit)) (ELit (LString "-c"))) (EVar "gcSectionsCflags")) (EListLit (EVar "provC") (ELit (LString "-o")) (EVar "provO")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling the build-provenance stamp failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "provO")))))))))))
(DTypeSig false "provenanceSource" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "provenanceSource" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "fingerprint") (EApp (EVar "stampSafe") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (DoLet false false (PVar "commit") (EApp (EVar "stampSafe") (EApp (EVar "stampCommit") (EVar "projRoot")))) (DoLet false false (PVar "date") (EApp (EVar "stampSafe") (EApp (EVar "stampDate") (ELit LUnit)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "const char mdk_build_fingerprint_str[] = \"")) (EVar "fingerprint") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_commit_str[] = \"")) (EVar "commit") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_date_str[] = \"")) (EVar "date") (ELit (LString "\";\n")))))))
(DTypeSig false "stampSafe" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stampSafe" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "s")) (EApp (EApp (EVar "contains") (ELit (LString "\\"))) (EVar "s"))) (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "s"))) (ELit (LString "")) (EVar "s")))
(DTypeSig false "stampCommit" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampCommit" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "rev-parse")) (ELit (LString "--short")) (ELit (LString "HEAD"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "short") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "short") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "short") (EApp (EVar "stampDirtySuffix") (EVar "projRoot"))))))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "stampDirtySuffix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDirtySuffix" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "status")) (ELit (LString "--porcelain"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString ""))) (ELit (LString "")) (ELit (LString "-dirty")))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "stampDate" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDate" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "date"))) (EListLit (ELit (LString "-u")) (ELit (LString "+%Y-%m-%d")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm PWild () (ELit (LString "")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "clang_flags") ((mem "gcSectionsCflags" false) (mem "clangOptFlag" false))))
(DUse false (UseGroup ("driver" "build_output") ((mem "couldNotWrite" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("io") ((mem "runCommandOk" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DTypeSig true "provenanceObject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "provenanceObject" ((PVar "cc") (PVar "tmpDir") (PVar "projRoot")) (EBlock (DoLet false false (PVar "provC") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.c")))) (DoLet false false (PVar "provO") (EApp (EApp (EVar "joinPath") (EVar "tmpDir")) (ELit (LString "provenance.o")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "provC")) (EApp (EVar "provenanceSource") (EVar "projRoot"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "couldNotWrite") (ELit (LString "the build-provenance source"))) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "ccArgs") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EVar "clangOptFlag") (ELit LUnit)) (ELit (LString "-c"))) (EVar "gcSectionsCflags")) (EListLit (EVar "provC") (ELit (LString "-o")) (EVar "provO")))) (DoExpr (EMatch (EApp (EApp (EVar "runCommandOk") (EVar "cc")) (EVar "ccArgs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "error: compiling the build-provenance stamp failed\n")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "provO")))))))))))
(DTypeSig false "provenanceSource" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "provenanceSource" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "fingerprint") (EApp (EVar "stampSafe") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (DoLet false false (PVar "commit") (EApp (EVar "stampSafe") (EApp (EVar "stampCommit") (EVar "projRoot")))) (DoLet false false (PVar "date") (EApp (EVar "stampSafe") (EApp (EVar "stampDate") (ELit LUnit)))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "const char mdk_build_fingerprint_str[] = \"")) (EVar "fingerprint") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_commit_str[] = \"")) (EVar "commit") (ELit (LString "\";\n")) (ELit (LString "const char mdk_build_date_str[] = \"")) (EVar "date") (ELit (LString "\";\n")))))))
(DTypeSig false "stampSafe" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stampSafe" ((PVar "s")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "\""))) (EVar "s")) (EApp (EApp (EVar "contains") (ELit (LString "\\"))) (EVar "s"))) (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "s"))) (ELit (LString "")) (EVar "s")))
(DTypeSig false "stampCommit" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampCommit" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "rev-parse")) (ELit (LString "--short")) (ELit (LString "HEAD"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EBlock (DoLet false false (PVar "short") (EApp (EVar "trimAscii") (EVar "out"))) (DoExpr (EIf (EBinOp "==" (EVar "short") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EVar "short") (EApp (EVar "stampDirtySuffix") (EVar "projRoot"))))))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "stampDirtySuffix" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDirtySuffix" ((PVar "projRoot")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "projRoot") (ELit (LString "status")) (ELit (LString "--porcelain"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EIf (EBinOp "==" (EApp (EVar "trimAscii") (EVar "out")) (ELit (LString ""))) (ELit (LString "")) (ELit (LString "-dirty")))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "stampDate" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "stampDate" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "date"))) (EListLit (ELit (LString "-u")) (ELit (LString "+%Y-%m-%d")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "trimAscii") (EVar "out"))) (arm PWild () (ELit (LString "")))))
