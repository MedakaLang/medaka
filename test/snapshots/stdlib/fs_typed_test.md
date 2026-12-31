# META
source_lines=363
stages=DESUGAR,MARK
# SOURCE
-- Tests for the file primitives as `fs` types their errors: `Fs.readFile`,
-- `Fs.writeFile`, `Fs.listDir` and the rest.
--
-- Nothing here starts a process, so the file runs under `medaka test` on the VM, on the
-- tree evaluator and natively.

import array as A
import bytes as B
import fs as Fs
import fs.{errCode}
import io_error.{IoError, Kind(..), toHostText}
import list.{sort}
import path.{join}
import string.{endsWith, startsWith}
import test.{Expectation, expectAll, expectEqual, expectNone, expectTrue, fail}
import test_process.{withScratchDir}

-- The kind of an `fs` function's error, `None` for a success.
failureKind : Result IoError a -> Option Kind
failureKind (Ok _) = None
failureKind (Err e) = Some e.kind

-- The subject of an `fs` function's error, `None` for a success.
failureSubject : Result IoError a -> Option String
failureSubject (Ok _) = None
failureSubject (Err e) = e.subject

-- The code of an `fs` function's error, `"Ok"` for a success.
typedCode : Result IoError a -> String
typedCode (Ok _) = "Ok"
typedCode (Err e) = e.code

-- The token a primitive's `Err` opens with, `"Ok"` for a success.
hostCode : Result String a -> String
hostCode (Ok _) = "Ok"
hostCode (Err e) = errCode e

-- The expectation a run of setup and reads arrived at, or its first failure.
settled : Result IoError Expectation -> Expectation
settled (Ok e) = e
settled (Err e) =
  fail "an operation that should succeed failed: \{toHostText e}"

test "writeFile then readFile gives the text back, and appendFile adds to it" = withScratchDir
  (dir =>
    let path = join dir "a.txt"
    let run = do
      () <- Fs.writeFile path "one\n"
      first <- Fs.readFile path
      () <- Fs.appendFile path "two\n"
      second <- Fs.readFile path
      () <- Fs.writeFile path "three\n"
      third <- Fs.readFile path
      Ok
        (expectAll [
          expectEqual "one\n" first,
          expectEqual "one\ntwo\n" second,
          expectEqual "three\n" third,
        ])
    settled run)

test "appendFile makes a file that is not there" = withScratchDir (dir =>
  let path = join dir "new.txt"
  let run = do
    () <- Fs.appendFile path "x"
    text <- Fs.readFile path
    Ok (expectEqual "x" text)
  settled run)

test "a failed read names its kind, its code and the path" = withScratchDir
  (dir =>
    let missing = join dir "missing.txt"
    expectAll [
      expectEqual (Some NotFound) (failureKind (Fs.readFile missing)),
      expectEqual "ENOENT" (typedCode (Fs.readFile missing)),
      expectEqual (Some missing) (failureSubject (Fs.readFile missing)),
      expectEqual (Some IsADirectory) (failureKind (Fs.readFile dir)),
      expectEqual (Some NotFound) (failureKind (Fs.readFileBytes missing)),
      expectEqual (Some missing) (failureSubject (Fs.readFileBytes missing)),
    ])

test "readFile refuses a file that is not UTF-8 and readFileBytes reads it" = withScratchDir
  (dir =>
    let path = join dir "not-utf8.bin"
    let content = B.fromArrayAssumeByteDomain [|0x61, 0xc0, 0xae|]
    let run = do
      () <- Fs.writeFileBytes path content
      back <- Fs.readFileBytes path
      Ok
        (expectAll [
          expectEqual [|0x61, 0xc0, 0xae|] (B.toArray back),
          expectEqual (Some InvalidData) (failureKind (Fs.readFile path)),
          expectEqual (Some path) (failureSubject (Fs.readFile path)),
        ])
    settled run)

test "readFileBytes gives a whole file of many blocks, and the empty bytes of an empty one" = withScratchDir
  (dir =>
    let big = join dir "whole.bin"
    let empty = join dir "empty.bin"
    let payload =
      B.fromArrayAssumeByteDomain (A.makeWith 200005 (i => i * 7 % 256))
    let run = do
      () <- Fs.writeFileBytes big payload
      () <- Fs.writeFileBytes empty (B.fromArrayAssumeByteDomain [||])
      whole <- Fs.readFileBytes big
      none <- Fs.readFileBytes empty
      Ok
        (expectAll [
          expectEqual (B.length payload) (B.length whole),
          expectNone (firstDifference payload whole),
          expectEqual 0 (B.length none),
        ])
    settled run)

-- The first index at which two byte strings differ. The whole-file test
-- compares 200005 bytes this way because a failure of `expectEqual` on them
-- would render both.
firstDifference : B.Bytes -> B.Bytes -> Option Int
firstDifference a b = go 0
  where
    go i =
      if i >= B.length a then
        None
      else if B.get i a == B.get i b then
        go (i + 1)
      else
        Some i

test "writeFile does not make the directory of its file" = withScratchDir
  (dir =>
    let path = join (join dir "no-such-dir") "a.txt"
    expectAll [
      expectEqual (Some NotFound) (failureKind (Fs.writeFile path "x")),
      expectEqual (Some path) (failureSubject (Fs.writeFile path "x")),
      expectEqual
        (Some NotFound)
        (failureKind
          (Fs.writeFileBytes path (B.fromArrayAssumeByteDomain [||]))),
      expectEqual (Some NotFound) (failureKind (Fs.appendFile path "x")),
    ])

test "listDir gives the bare names of a directory's entries" = withScratchDir
  (dir =>
    let file = join dir "b.txt"
    let run = do
      () <- Fs.writeFile file "x"
      () <- Fs.makeDir (join dir "a")
      names <- Fs.listDir dir
      Ok
        (expectAll [
          expectEqual ["a", "b.txt"] (sort names),
          expectEqual (Some NotADirectory) (failureKind (Fs.listDir file)),
          expectEqual (Some file) (failureSubject (Fs.listDir file)),
          expectEqual
            (Some NotFound)
            (failureKind (Fs.listDir (join dir "missing"))),
        ])
    settled run)

test "makeDir makes one directory and refuses one that is there" = withScratchDir
  (dir =>
    let made = join dir "d"
    let deep = join (join dir "x") "y"
    let run = do
      () <- Fs.makeDir made
      isDir <- Fs.isDir made
      Ok
        (expectAll [
          expectTrue isDir,
          expectEqual (Some AlreadyExists) (failureKind (Fs.makeDir made)),
          expectEqual (Some made) (failureSubject (Fs.makeDir made)),
          expectEqual (Some NotFound) (failureKind (Fs.makeDir deep)),
        ])
    settled run)

test "removeFile and removeDir delete an entry of their own kind" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    let sub = join dir "d"
    let inner = join sub "g.txt"
    let run = do
      () <- Fs.writeFile file "x"
      () <- Fs.makeDir sub
      () <- Fs.writeFile inner "x"
      let full = failureKind (Fs.removeDir sub)
      let fileAsDir = failureKind (Fs.removeDir file)
      () <- Fs.removeFile inner
      () <- Fs.removeDir sub
      () <- Fs.removeFile file
      names <- Fs.listDir dir
      Ok
        (expectAll [
          expectEqual (Some DirectoryNotEmpty) full,
          expectEqual (Some NotADirectory) fileAsDir,
          expectEqual [] names,
          expectEqual (Some NotFound) (failureKind (Fs.removeFile file)),
          expectEqual (Some file) (failureSubject (Fs.removeFile file)),
          expectEqual (Some NotFound) (failureKind (Fs.removeDir sub)),
        ])
    settled run)

test "rename moves a file, and a failure is about the source" = withScratchDir
  (dir =>
    let from = join dir "from.txt"
    let to = join dir "to.txt"
    let run = do
      () <- Fs.writeFile from "moved"
      () <- Fs.writeFile to "replaced"
      () <- Fs.rename from to
      text <- Fs.readFile to
      Ok
        (expectAll [
          expectEqual "moved" text,
          expectEqual (Some NotFound) (failureKind (Fs.readFile from)),
          expectEqual (Some NotFound) (failureKind (Fs.rename from to)),
          expectEqual (Some from) (failureSubject (Fs.rename from to)),
        ])
    settled run)

test "canonicalizePath resolves a path that exists" = withScratchDir (dir =>
  let file = join dir "f.txt"
  let run = do
    () <- Fs.writeFile file "x"
    real <- Fs.canonicalizePath (join (join dir ".") "f.txt")
    Ok
      (expectAll [
        expectTrue (startsWith "/" real),
        expectTrue (endsWith "/f.txt" real),
        expectEqual
          (Some NotFound)
          (failureKind (Fs.canonicalizePath (join dir "missing"))),
        expectEqual
          (Some (join dir "missing"))
          (failureSubject (Fs.canonicalizePath (join dir "missing"))),
      ])
  settled run)

test "createSymlink stores a target that readLink gives back" = withScratchDir
  (dir =>
    let link = join dir "link"
    let file = join dir "f.txt"
    let run = do
      () <- Fs.writeFile file "x"
      () <- Fs.createSymlink "no/such/target" link
      target <- Fs.readLink link
      Ok
        (expectAll [
          expectEqual "no/such/target" target,
          expectEqual
            (Some AlreadyExists)
            (failureKind (Fs.createSymlink "other" link)),
          expectEqual
            (Some link)
            (failureSubject (Fs.createSymlink "other" link)),
          expectEqual (Some InvalidInput) (failureKind (Fs.readLink file)),
          expectEqual (Some file) (failureSubject (Fs.readLink file)),
          expectEqual
            (Some NotFound)
            (failureKind (Fs.readLink (join dir "missing"))),
        ])
    settled run)

test "setFileMode sets the bits fileMode reads" = withScratchDir (dir =>
  let file = join dir "f.txt"
  let missing = join dir "missing"
  let run = do
    () <- Fs.writeFile file "x"
    () <- Fs.setFileMode file 0o600
    narrow <- Fs.fileMode file
    () <- Fs.setFileMode file 0o644
    wide <- Fs.fileMode file
    Ok
      (expectAll [
        expectEqual 0o600 narrow,
        expectEqual 0o644 wide,
        expectEqual
          (Some InvalidInput)
          (failureKind (Fs.setFileMode file 4096)),
        expectEqual (Some NotFound) (failureKind (Fs.fileMode missing)),
        expectEqual (Some missing) (failureSubject (Fs.fileMode missing)),
        expectEqual (Some NotFound) (failureKind (Fs.setFileMode missing 0o600)),
      ])
  settled run)

test "setModifiedTime sets the time stat reads" = withScratchDir (dir =>
  let file = join dir "f.txt"
  let missing = join dir "missing"
  let run = do
    () <- Fs.writeFile file "x"
    () <- Fs.setModifiedTime file 1700000000.0
    st <- Fs.stat file
    Ok
      (expectAll [
        expectEqual 1700000000.0 st.mtime,
        expectEqual
          (Some InvalidInput)
          (failureKind (Fs.setModifiedTime file (0.0 - 1.0))),
        expectEqual
          (Some NotFound)
          (failureKind (Fs.setModifiedTime missing 1700000000.0)),
        expectEqual
          (Some missing)
          (failureSubject (Fs.setModifiedTime missing 1700000000.0)),
      ])
  settled run)

test "fsync flushes a file and a directory" = withScratchDir (dir =>
  let file = join dir "f.txt"
  let missing = join dir "missing"
  let run = do
    () <- Fs.writeFile file "x"
    () <- Fs.fsync file
    () <- Fs.fsync dir
    Ok
      (expectAll [
        expectEqual (Some NotFound) (failureKind (Fs.fsync missing)),
        expectEqual (Some missing) (failureSubject (Fs.fsync missing)),
      ])
  settled run)

-- The typed form reads the primitive's own text, so on a path that is not
-- there each carries the code its primitive reports.
test "a typed error carries the code of its primitive" = withScratchDir (dir =>
  let missing = join dir "missing"
  let inMissing = join missing "x"
  expectAll [
    expectEqual (hostCode (readFile missing)) (typedCode (Fs.readFile missing)),
    expectEqual
      (hostCode (readFileBytes missing))
      (typedCode (Fs.readFileBytes missing)),
    expectEqual
      (hostCode (writeFile inMissing "x"))
      (typedCode (Fs.writeFile inMissing "x")),
    expectEqual
      (hostCode (appendFile inMissing "x"))
      (typedCode (Fs.appendFile inMissing "x")),
    expectEqual (hostCode (listDir missing)) (typedCode (Fs.listDir missing)),
    expectEqual
      (hostCode (makeDir inMissing))
      (typedCode (Fs.makeDir inMissing)),
    expectEqual
      (hostCode (removeFile missing))
      (typedCode (Fs.removeFile missing)),
    expectEqual
      (hostCode (removeDir missing))
      (typedCode (Fs.removeDir missing)),
    expectEqual
      (hostCode (rename missing inMissing))
      (typedCode (Fs.rename missing inMissing)),
    expectEqual
      (hostCode (canonicalizePath missing))
      (typedCode (Fs.canonicalizePath missing)),
    expectEqual (hostCode (readLink missing)) (typedCode (Fs.readLink missing)),
    expectEqual (hostCode (fileMode missing)) (typedCode (Fs.fileMode missing)),
    expectEqual
      (hostCode (setFileMode missing 0o600))
      (typedCode (Fs.setFileMode missing 0o600)),
    expectEqual
      (hostCode (setModifiedTime missing 1.0))
      (typedCode (Fs.setModifiedTime missing 1.0)),
    expectEqual (hostCode (fsync missing)) (typedCode (Fs.fsync missing)),
  ])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("fs") "Fs"))
(DUse false (UseGroup ("fs") ((mem "errCode" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "toHostText" false))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectTrue" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "failureKind" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Kind"))))
(DFunDef false "failureKind" ((PCon "Ok" PWild)) (EVar "None"))
(DFunDef false "failureKind" ((PCon "Err" (PVar "e"))) (EApp (EVar "Some") (EFieldAccess (EVar "e") "kind")))
(DTypeSig false "failureSubject" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "failureSubject" ((PCon "Ok" PWild)) (EVar "None"))
(DFunDef false "failureSubject" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "subject"))
(DTypeSig false "typedCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "typedCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "typedCode" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "code"))
(DTypeSig false "hostCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "hostCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "hostCode" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "settled" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Expectation")) (TyCon "Expectation")))
(DFunDef false "settled" ((PCon "Ok" (PVar "e"))) (EVar "e"))
(DFunDef false "settled" ((PCon "Err" (PVar "e"))) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "an operation that should succeed failed: ")) (EApp (EVar "$core.display") (EApp (EVar "toHostText") (EVar "e")))) (ELit (LString "")))))
(DTest false "writeFile then readFile gives the text back, and appendFile adds to it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "path")) (ELit (LString "one\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "path"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.appendFile") (EVar "path")) (ELit (LString "two\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "path"))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "path")) (ELit (LString "three\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "path"))) (ELam ((PVar "third")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "one\n"))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LString "one\ntwo\n"))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (ELit (LString "three\n"))) (EVar "third")))))))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "appendFile makes a file that is not there" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "new.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.appendFile") (EVar "path")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "path"))) (ELam ((PVar "text")) (EApp (EVar "Ok") (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EVar "text")))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "a failed read names its kind, its code and the path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "typedCode") (EApp (EVar "Fs.readFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.readFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "IsADirectory"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFile") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFileBytes") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.readFileBytes") (EVar "missing")))))))))))
(DTest false "readFile refuses a file that is not UTF-8 and readFileBytes reads it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "not-utf8.bin")))) (DoLet false false (PVar "content") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174))))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFileBytes") (EVar "path")) (EVar "content"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFileBytes") (EVar "path"))) (ELam ((PVar "back")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174)))) (EApp (EVar "B.toArray") (EVar "back"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "InvalidData"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFile") (EVar "path")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "path"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.readFile") (EVar "path")))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "readFileBytes gives a whole file of many blocks, and the empty bytes of an empty one" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "big") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "whole.bin")))) (DoLet false false (PVar "empty") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "empty.bin")))) (DoLet false false (PVar "payload") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 200005))) (ELam ((PVar "i")) (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7))) (ELit (LInt 256))))))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFileBytes") (EVar "big")) (EVar "payload"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFileBytes") (EVar "empty")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFileBytes") (EVar "big"))) (ELam ((PVar "whole")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFileBytes") (EVar "empty"))) (ELam ((PVar "none")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "B.length") (EVar "payload"))) (EApp (EVar "B.length") (EVar "whole"))) (EApp (EVar "expectNone") (EApp (EApp (EVar "firstDifference") (EVar "payload")) (EVar "whole"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "none"))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTypeSig false "firstDifference" (TyFun (TyCon "B.Bytes") (TyFun (TyCon "B.Bytes") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "firstDifference" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "B.length") (EVar "a"))) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "B.get") (EVar "i")) (EVar "a")) (EApp (EApp (EVar "B.get") (EVar "i")) (EVar "b"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "Some") (EVar "i"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTest false "writeFile does not make the directory of its file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "no-such-dir")))) (ELit (LString "a.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.writeFile") (EVar "path")) (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "path"))) (EApp (EVar "failureSubject") (EApp (EApp (EVar "Fs.writeFile") (EVar "path")) (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.writeFileBytes") (EVar "path")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.appendFile") (EVar "path")) (ELit (LString "x"))))))))))))
(DTest false "listDir gives the bare names of a directory's entries" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "b.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.makeDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.listDir") (EVar "dir"))) (ELam ((PVar "names")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b.txt")))) (EApp (EVar "sort") (EVar "names"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotADirectory"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.listDir") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "file"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.listDir") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.listDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "makeDir makes one directory and refuses one that is there" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "d")))) (DoLet false false (PVar "deep") (EApp (EApp (EVar "join") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "x")))) (ELit (LString "y")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.makeDir") (EVar "made"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.isDir") (EVar "made"))) (ELam ((PVar "isDir")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EVar "isDir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "AlreadyExists"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.makeDir") (EVar "made")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "made"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.makeDir") (EVar "made")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.makeDir") (EVar "deep")))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "removeFile and removeDir delete an entry of their own kind" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "sub") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "d")))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "join") (EVar "sub")) (ELit (LString "g.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.makeDir") (EVar "sub"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "inner")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (ELet false (PVar "full") (EApp (EVar "failureKind") (EApp (EVar "Fs.removeDir") (EVar "sub"))) (ELet false (PVar "fileAsDir") (EApp (EVar "failureKind") (EApp (EVar "Fs.removeDir") (EVar "file"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.removeFile") (EVar "inner"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.removeDir") (EVar "sub"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.removeFile") (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.listDir") (EVar "dir"))) (ELam ((PVar "names")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "DirectoryNotEmpty"))) (EVar "full")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotADirectory"))) (EVar "fileAsDir")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "names")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.removeFile") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "file"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.removeFile") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.removeDir") (EVar "sub")))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "rename moves a file, and a failure is about the source" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "from") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "from.txt")))) (DoLet false false (PVar "to") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "to.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "from")) (ELit (LString "moved")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "to")) (ELit (LString "replaced")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.rename") (EVar "from")) (EVar "to"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "to"))) (ELam ((PVar "text")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "moved"))) (EVar "text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFile") (EVar "from")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.rename") (EVar "from")) (EVar "to")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "from"))) (EApp (EVar "failureSubject") (EApp (EApp (EVar "Fs.rename") (EVar "from")) (EVar "to")))))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "canonicalizePath resolves a path that exists" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.canonicalizePath") (EApp (EApp (EVar "join") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".")))) (ELit (LString "f.txt"))))) (ELam ((PVar "real")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "real"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "endsWith") (ELit (LString "/f.txt"))) (EVar "real"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.canonicalizePath") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing"))))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.canonicalizePath") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "createSymlink stores a target that readLink gives back" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "link")))) (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.createSymlink") (ELit (LString "no/such/target"))) (EVar "link"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readLink") (EVar "link"))) (ELam ((PVar "target")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "no/such/target"))) (EVar "target")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "AlreadyExists"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.createSymlink") (ELit (LString "other"))) (EVar "link")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "link"))) (EApp (EVar "failureSubject") (EApp (EApp (EVar "Fs.createSymlink") (ELit (LString "other"))) (EVar "link")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "InvalidInput"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readLink") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "file"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.readLink") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readLink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "setFileMode sets the bits fileMode reads" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.setFileMode") (EVar "file")) (ELit (LInt 384)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.fileMode") (EVar "file"))) (ELam ((PVar "narrow")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.setFileMode") (EVar "file")) (ELit (LInt 420)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.fileMode") (EVar "file"))) (ELam ((PVar "wide")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 384))) (EVar "narrow")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 420))) (EVar "wide")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "InvalidInput"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.setFileMode") (EVar "file")) (ELit (LInt 4096))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.fileMode") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.fileMode") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.setFileMode") (EVar "missing")) (ELit (LInt 384))))))))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "setModifiedTime sets the time stat reads" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.stat") (EVar "file"))) (ELam ((PVar "st")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LFloat 1700000000.0))) (EFieldAccess (EVar "st") "mtime")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "InvalidInput"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "file")) (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1.0)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "missing")) (ELit (LFloat 1700000000.0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "missing")) (ELit (LFloat 1700000000.0))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "fsync flushes a file and a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.fsync") (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.fsync") (EVar "dir"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.fsync") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.fsync") (EVar "missing")))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "a typed error carries the code of its primitive" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (DoLet false false (PVar "inMissing") (EApp (EApp (EVar "join") (EVar "missing")) (ELit (LString "x")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "readFile") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.readFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "readFileBytes") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.readFileBytes") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "writeFile") (EVar "inMissing")) (ELit (LString "x"))))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.writeFile") (EVar "inMissing")) (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "appendFile") (EVar "inMissing")) (ELit (LString "x"))))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.appendFile") (EVar "inMissing")) (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "listDir") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.listDir") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "makeDir") (EVar "inMissing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.makeDir") (EVar "inMissing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "removeFile") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.removeFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "removeDir") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.removeDir") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "rename") (EVar "missing")) (EVar "inMissing")))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.rename") (EVar "missing")) (EVar "inMissing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "canonicalizePath") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.canonicalizePath") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "readLink") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.readLink") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "fileMode") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.fileMode") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "setFileMode") (EVar "missing")) (ELit (LInt 384))))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.setFileMode") (EVar "missing")) (ELit (LInt 384))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "setModifiedTime") (EVar "missing")) (ELit (LFloat 1.0))))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "missing")) (ELit (LFloat 1.0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "fsync") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.fsync") (EVar "missing")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("fs") "Fs"))
(DUse false (UseGroup ("fs") ((mem "errCode" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "toHostText" false))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectTrue" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "failureKind" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Kind"))))
(DFunDef false "failureKind" ((PCon "Ok" PWild)) (EVar "None"))
(DFunDef false "failureKind" ((PCon "Err" (PVar "e"))) (EApp (EVar "Some") (EFieldAccess (EVar "e") "kind")))
(DTypeSig false "failureSubject" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "failureSubject" ((PCon "Ok" PWild)) (EVar "None"))
(DFunDef false "failureSubject" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "subject"))
(DTypeSig false "typedCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "typedCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "typedCode" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "code"))
(DTypeSig false "hostCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "hostCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "hostCode" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "settled" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Expectation")) (TyCon "Expectation")))
(DFunDef false "settled" ((PCon "Ok" (PVar "e"))) (EVar "e"))
(DFunDef false "settled" ((PCon "Err" (PVar "e"))) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "an operation that should succeed failed: ")) (EApp (EVar "$core.display") (EApp (EVar "toHostText") (EVar "e")))) (ELit (LString "")))))
(DTest false "writeFile then readFile gives the text back, and appendFile adds to it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "path")) (ELit (LString "one\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "path"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.appendFile") (EVar "path")) (ELit (LString "two\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "path"))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "path")) (ELit (LString "three\n")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "path"))) (ELam ((PVar "third")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "one\n"))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LString "one\ntwo\n"))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (ELit (LString "three\n"))) (EVar "third")))))))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "appendFile makes a file that is not there" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "new.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.appendFile") (EVar "path")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "path"))) (ELam ((PVar "text")) (EApp (EVar "Ok") (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EVar "text")))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "a failed read names its kind, its code and the path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "typedCode") (EApp (EVar "Fs.readFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.readFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "IsADirectory"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFile") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFileBytes") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.readFileBytes") (EVar "missing")))))))))))
(DTest false "readFile refuses a file that is not UTF-8 and readFileBytes reads it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "not-utf8.bin")))) (DoLet false false (PVar "content") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174))))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFileBytes") (EVar "path")) (EVar "content"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFileBytes") (EVar "path"))) (ELam ((PVar "back")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174)))) (EApp (EVar "B.toArray") (EVar "back"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "InvalidData"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFile") (EVar "path")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "path"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.readFile") (EVar "path")))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "readFileBytes gives a whole file of many blocks, and the empty bytes of an empty one" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "big") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "whole.bin")))) (DoLet false false (PVar "empty") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "empty.bin")))) (DoLet false false (PVar "payload") (EApp (EVar "B.fromArrayAssumeByteDomain") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 200005))) (ELam ((PVar "i")) (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7))) (ELit (LInt 256))))))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFileBytes") (EVar "big")) (EVar "payload"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFileBytes") (EMethodRef "empty")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFileBytes") (EVar "big"))) (ELam ((PVar "whole")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFileBytes") (EMethodRef "empty"))) (ELam ((PVar "none")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "B.length") (EVar "payload"))) (EApp (EVar "B.length") (EVar "whole"))) (EApp (EVar "expectNone") (EApp (EApp (EVar "firstDifference") (EVar "payload")) (EVar "whole"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EVar "none"))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTypeSig false "firstDifference" (TyFun (TyCon "B.Bytes") (TyFun (TyCon "B.Bytes") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "firstDifference" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "B.length") (EVar "a"))) (EVar "None") (EIf (EBinOp "==" (EApp (EApp (EVar "B.get") (EVar "i")) (EVar "a")) (EApp (EApp (EVar "B.get") (EVar "i")) (EVar "b"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "Some") (EVar "i"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTest false "writeFile does not make the directory of its file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "no-such-dir")))) (ELit (LString "a.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.writeFile") (EVar "path")) (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "path"))) (EApp (EVar "failureSubject") (EApp (EApp (EVar "Fs.writeFile") (EVar "path")) (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.writeFileBytes") (EVar "path")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.appendFile") (EVar "path")) (ELit (LString "x"))))))))))))
(DTest false "listDir gives the bare names of a directory's entries" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "b.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.makeDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.listDir") (EVar "dir"))) (ELam ((PVar "names")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b.txt")))) (EApp (EVar "sort") (EVar "names"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotADirectory"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.listDir") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "file"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.listDir") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.listDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "makeDir makes one directory and refuses one that is there" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "d")))) (DoLet false false (PVar "deep") (EApp (EApp (EVar "join") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "x")))) (ELit (LString "y")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.makeDir") (EVar "made"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.isDir") (EVar "made"))) (ELam ((PVar "isDir")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EVar "isDir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "AlreadyExists"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.makeDir") (EVar "made")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "made"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.makeDir") (EVar "made")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.makeDir") (EVar "deep")))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "removeFile and removeDir delete an entry of their own kind" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "sub") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "d")))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "join") (EMethodRef "sub")) (ELit (LString "g.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.makeDir") (EMethodRef "sub"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "inner")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (ELet false (PVar "full") (EApp (EVar "failureKind") (EApp (EVar "Fs.removeDir") (EMethodRef "sub"))) (ELet false (PVar "fileAsDir") (EApp (EVar "failureKind") (EApp (EVar "Fs.removeDir") (EVar "file"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.removeFile") (EVar "inner"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.removeDir") (EMethodRef "sub"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.removeFile") (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.listDir") (EVar "dir"))) (ELam ((PVar "names")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "DirectoryNotEmpty"))) (EVar "full")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotADirectory"))) (EVar "fileAsDir")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "names")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.removeFile") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "file"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.removeFile") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.removeDir") (EMethodRef "sub")))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "rename moves a file, and a failure is about the source" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "from") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "from.txt")))) (DoLet false false (PVar "to") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "to.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "from")) (ELit (LString "moved")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "to")) (ELit (LString "replaced")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.rename") (EVar "from")) (EVar "to"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readFile") (EVar "to"))) (ELam ((PVar "text")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "moved"))) (EVar "text")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readFile") (EVar "from")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.rename") (EVar "from")) (EVar "to")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "from"))) (EApp (EVar "failureSubject") (EApp (EApp (EVar "Fs.rename") (EVar "from")) (EVar "to")))))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "canonicalizePath resolves a path that exists" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.canonicalizePath") (EApp (EApp (EVar "join") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".")))) (ELit (LString "f.txt"))))) (ELam ((PVar "real")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "real"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "endsWith") (ELit (LString "/f.txt"))) (EVar "real"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.canonicalizePath") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing"))))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.canonicalizePath") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "createSymlink stores a target that readLink gives back" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "link")))) (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.createSymlink") (ELit (LString "no/such/target"))) (EVar "link"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.readLink") (EVar "link"))) (ELam ((PVar "target")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "no/such/target"))) (EVar "target")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "AlreadyExists"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.createSymlink") (ELit (LString "other"))) (EVar "link")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "link"))) (EApp (EVar "failureSubject") (EApp (EApp (EVar "Fs.createSymlink") (ELit (LString "other"))) (EVar "link")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "InvalidInput"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readLink") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "file"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.readLink") (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.readLink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "setFileMode sets the bits fileMode reads" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.setFileMode") (EVar "file")) (ELit (LInt 384)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.fileMode") (EVar "file"))) (ELam ((PVar "narrow")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.setFileMode") (EVar "file")) (ELit (LInt 420)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.fileMode") (EVar "file"))) (ELam ((PVar "wide")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 384))) (EVar "narrow")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 420))) (EVar "wide")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "InvalidInput"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.setFileMode") (EVar "file")) (ELit (LInt 4096))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.fileMode") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.fileMode") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.setFileMode") (EVar "missing")) (ELit (LInt 384))))))))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "setModifiedTime sets the time stat reads" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.stat") (EVar "file"))) (ELam ((PVar "st")) (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LFloat 1700000000.0))) (EFieldAccess (EVar "st") "mtime")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "InvalidInput"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "file")) (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1.0)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "missing")) (ELit (LFloat 1700000000.0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "missing")) (ELit (LFloat 1700000000.0))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "fsync flushes a file and a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (DoLet false false (PVar "run") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Fs.writeFile") (EVar "file")) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.fsync") (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Fs.fsync") (EVar "dir"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "NotFound"))) (EApp (EVar "failureKind") (EApp (EVar "Fs.fsync") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "missing"))) (EApp (EVar "failureSubject") (EApp (EVar "Fs.fsync") (EVar "missing")))))))))))))))))))) (DoExpr (EApp (EVar "settled") (EVar "run")))))))
(DTest false "a typed error carries the code of its primitive" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (DoLet false false (PVar "inMissing") (EApp (EApp (EVar "join") (EVar "missing")) (ELit (LString "x")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "readFile") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.readFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "readFileBytes") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.readFileBytes") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "writeFile") (EVar "inMissing")) (ELit (LString "x"))))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.writeFile") (EVar "inMissing")) (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "appendFile") (EVar "inMissing")) (ELit (LString "x"))))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.appendFile") (EVar "inMissing")) (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "listDir") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.listDir") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "makeDir") (EVar "inMissing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.makeDir") (EVar "inMissing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "removeFile") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.removeFile") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "removeDir") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.removeDir") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "rename") (EVar "missing")) (EVar "inMissing")))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.rename") (EVar "missing")) (EVar "inMissing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "canonicalizePath") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.canonicalizePath") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "readLink") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.readLink") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "fileMode") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.fileMode") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "setFileMode") (EVar "missing")) (ELit (LInt 384))))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.setFileMode") (EVar "missing")) (ELit (LInt 384))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EApp (EVar "setModifiedTime") (EVar "missing")) (ELit (LFloat 1.0))))) (EApp (EVar "typedCode") (EApp (EApp (EVar "Fs.setModifiedTime") (EVar "missing")) (ELit (LFloat 1.0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "hostCode") (EApp (EVar "fsync") (EVar "missing")))) (EApp (EVar "typedCode") (EApp (EVar "Fs.fsync") (EVar "missing")))))))))))
