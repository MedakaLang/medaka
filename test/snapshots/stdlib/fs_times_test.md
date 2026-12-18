# META
source_lines=309
stages=DESUGAR,MARK
# SOURCE
-- Tests for the externs `readLink`, `createSymlink` and `setModifiedTime`, and for the
-- modification time `statFile` answers.
--
-- Nothing here starts a process, so the file runs under `medaka test` on the VM, on the
-- tree evaluator and natively. The tests that walk a tree with links in it are in
-- `stdlib/fs_links_test.mdk`.

import fs.{copyFile, copyTree, errCode, makeDirAll, stat}
import io_error.{IoError}
import path.{join}
import string.{repeat}
import test.{
  expectAll, expectEqual, expectFalse, expectTrue, expectWithin, fail
}
import test_process.{withScratchDir}

-- The token a host `Err` opens with, `"Ok"` for a success.
codeOf : Result String a -> String
codeOf (Ok _) = "Ok"
codeOf (Err e) = errCode e

-- The code of an `fs` function's error, `"Ok"` for a success.
ioCode : Result IoError a -> String
ioCode (Ok _) = "Ok"
ioCode (Err e) = e.code

-- The modification time of `path`, or the failure text.
mtimeOf : String -> <FileRead> Result String Float
mtimeOf path = map ((_, _, _, m) => m) (statFile path)

-- A microsecond: the resolution a time must survive being set and read back.
microsecond : Float
microsecond = 1e-06

test "a time with a fraction is read back as it was set" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => match (setModifiedTime file 1700000000.25, mtimeOf file)
        (Ok _, Ok m) => expectWithin 1700000000.25 m microsecond
        (Err e, _) => fail "setModifiedTime failed: \{e}"
        (_, Err e) => fail "statFile failed: \{e}")

test "a whole time is read back as it was set" = withScratchDir (dir =>
  let file = join dir "f.txt"
  match writeFile file "x"
    Err e => fail "setup failed: \{e}"
    Ok _ => match (setModifiedTime file 1700000000.0, mtimeOf file)
      (Ok _, Ok m) => expectWithin 1700000000.0 m microsecond
      (Err e, _) => fail "setModifiedTime failed: \{e}"
      (_, Err e) => fail "statFile failed: \{e}")

test "the time zero and a time before the present are read back" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => match (setModifiedTime file 0.0, mtimeOf file)
        (Ok _, Ok zero) => match (setModifiedTime file 86400.5, mtimeOf file)
          (Ok _, Ok day) => expectAll [
            expectWithin 0.0 zero microsecond,
            expectWithin 86400.5 day microsecond,
          ]
          _ => fail "second set failed"
        _ => fail "first set failed")

test "two files written in turn and given times half a second apart compare as older and newer" = withScratchDir
  (dir =>
    let older = join dir "older.txt"
    let newer = join dir "newer.txt"
    match (writeFile older "a", writeFile newer "b")
      (Ok _, Ok _) =>
        let olderSet = setModifiedTime older 1700000000.25
        let newerSet = setModifiedTime newer 1700000000.75
        match (olderSet, newerSet)
          (Ok _, Ok _) => match (mtimeOf older, mtimeOf newer)
            (Ok a, Ok b) => expectAll [
              expectTrue (a < b),
              expectWithin 0.5 (b - a) microsecond,
            ]
            _ => fail "statFile failed"
          _ => fail "setModifiedTime failed"
      _ => fail "setup failed")

test "fs.stat carries the same time as statFile" = withScratchDir (dir =>
  let file = join dir "f.txt"
  match writeFile file "x"
    Err e => fail "setup failed: \{e}"
    Ok _ => match setModifiedTime file 1700000000.5
      Err e => fail "setModifiedTime failed: \{e}"
      Ok _ => match stat file
        Err e => fail "stat failed: \{e}"
        Ok st => expectWithin 1700000000.5 st.mtime microsecond)

test "setModifiedTime on a directory sets the directory's time" = withScratchDir
  (dir => match setModifiedTime dir 1700000000.5
    Err e => fail "setModifiedTime failed: \{e}"
    Ok _ => match mtimeOf dir
      Ok m => expectWithin 1700000000.5 m microsecond
      Err e => fail "statFile failed: \{e}")

test "setModifiedTime on a missing path is ENOENT" = withScratchDir (dir =>
  expectEqual
    "ENOENT"
    (codeOf (setModifiedTime (join dir "absent") 1700000000.0)))

test "a negative time and a time that is not finite are refused and leave the time as it was" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    match (writeFile file "x", setModifiedTime file 1700000000.25)
      (Ok _, Ok _) =>
        let negative = codeOf (setModifiedTime file (-1.0))
        let notANumber = codeOf (setModifiedTime file (0.0 / 0.0))
        let infinite = codeOf (setModifiedTime file (1.0 / 0.0))
        let negativeInfinite = codeOf (setModifiedTime file (-1.0 / 0.0))
        match mtimeOf file
          Err e => fail "statFile failed: \{e}"
          Ok m => expectAll [
            expectEqual "EINVAL" negative,
            expectEqual "EINVAL" notANumber,
            expectEqual "EINVAL" infinite,
            expectEqual "EINVAL" negativeInfinite,
            expectWithin 1700000000.25 m microsecond,
          ]
      _ => fail "setup failed")

test "createSymlink then readLink gives a relative target back" = withScratchDir
  (dir =>
    let link = join dir "l"
    match createSymlink "sub/f.txt" link
      Err e => fail "createSymlink failed: \{e}"
      Ok _ => expectAll [
        expectEqual (Ok "sub/f.txt") (readLink link),
        expectEqual (Ok True) (isSymlink link),
      ])

test "createSymlink then readLink gives an absolute target back" = withScratchDir
  (dir =>
    let link = join dir "l"
    match createSymlink dir link
      Err e => fail "createSymlink failed: \{e}"
      Ok _ => expectAll [
        expectEqual (Ok dir) (readLink link),
        expectEqual (Ok True) (isSymlink link),
      ])

test "a link to a path that does not exist reads back and is a link" = withScratchDir
  (dir =>
    let link = join dir "l"
    match createSymlink "no/such/target" link
      Err e => fail "createSymlink failed: \{e}"
      Ok _ => expectAll [
        expectEqual (Ok "no/such/target") (readLink link),
        expectEqual (Ok True) (isSymlink link),
        expectFalse (fileExists link),
        expectTrue (pathEntryExists link),
      ])

test "a target of 300 characters comes back whole" = withScratchDir (dir =>
  let link = join dir "l"
  let target = repeat 300 "x"
  match createSymlink target link
    Err e => fail "createSymlink failed: \{e}"
    Ok _ => expectEqual (Ok target) (readLink link))

test "a target of 1000 characters comes back whole" = withScratchDir (dir =>
  let link = join dir "l"
  let target = "d/" ++ repeat 998 "y"
  match createSymlink target link
    Err e => fail "createSymlink failed: \{e}"
    Ok _ => expectEqual (Ok target) (readLink link))

test "a target with a space and a non-ASCII character comes back whole" = withScratchDir
  (dir =>
    let link = join dir "l"
    let target = "my dir/café ✓.txt"
    match createSymlink target link
      Err e => fail "createSymlink failed: \{e}"
      Ok _ => expectEqual (Ok target) (readLink link))

test "a link reads through to the file it names" = withScratchDir (dir =>
  let file = join dir "f.txt"
  let link = join dir "l"
  match writeFile file "contents"
    Err e => fail "setup failed: \{e}"
    Ok _ => match createSymlink "f.txt" link
      Err e => fail "createSymlink failed: \{e}"
      Ok _ => expectAll [
        expectEqual (Ok "contents") (readFile link),
        expectEqual (Ok "f.txt") (readLink link),
      ])

test "setModifiedTime on a link sets the time of what it names" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    let link = join dir "l"
    match (writeFile file "x", createSymlink "f.txt" link)
      (Ok _, Ok _) => match setModifiedTime link 1700000000.5
        Err e => fail "setModifiedTime failed: \{e}"
        Ok _ => match mtimeOf file
          Ok m => expectWithin 1700000000.5 m microsecond
          Err e => fail "statFile failed: \{e}"
      _ => fail "setup failed")

test "createSymlink onto an existing file is EEXIST and leaves the file as it was" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    match writeFile file "kept"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual "EEXIST" (codeOf (createSymlink "elsewhere" file)),
        expectEqual (Ok "kept") (readFile file),
        expectEqual (Ok False) (isSymlink file),
      ])

test "createSymlink onto an existing link is EEXIST and leaves the link as it was" = withScratchDir
  (dir =>
    let link = join dir "l"
    match createSymlink "first" link
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual "EEXIST" (codeOf (createSymlink "second" link)),
        expectEqual (Ok "first") (readLink link),
      ])

test "createSymlink onto an existing directory is EEXIST" = withScratchDir
  (dir => expectEqual "EEXIST" (codeOf (createSymlink "elsewhere" dir)))

test "createSymlink in a directory that is not there is ENOENT" = withScratchDir
  (dir =>
    expectEqual "ENOENT" (codeOf (createSymlink "t" (join dir "no/such/l"))))

test "readLink of a regular file is EINVAL" = withScratchDir (dir =>
  let file = join dir "f.txt"
  match writeFile file "x"
    Err e => fail "setup failed: \{e}"
    Ok _ => expectEqual "EINVAL" (codeOf (readLink file)))

test "readLink of a directory is EINVAL" =
  withScratchDir (dir => expectEqual "EINVAL" (codeOf (readLink dir)))

test "readLink of a missing path is ENOENT" = withScratchDir (dir =>
  expectEqual "ENOENT" (codeOf (readLink (join dir "absent"))))

test "copyFile gives the copy the permission bits of its source" = withScratchDir
  (dir =>
    let src = join dir "run.sh"
    let dst = join dir "copy.sh"
    match (writeFile src "#!/bin/sh\n", setFileMode src 0o755)
      (Ok _, Ok _) => match copyFile src dst
        Err e => fail "copyFile failed: \{e}"
        Ok _ => expectAll [
          expectEqual (Ok 0o755) (fileMode dst),
          expectEqual (Ok "#!/bin/sh\n") (readFile dst),
        ]
      _ => fail "setup failed")

test "copyFile of a read-only file gives a read-only copy" = withScratchDir
  (dir =>
    let src = join dir "a.txt"
    let dst = join dir "b.txt"
    match (writeFile src "a", setFileMode src 0o444)
      (Ok _, Ok _) => match copyFile src dst
        Err e => fail "copyFile failed: \{e}"
        Ok _ => expectAll [
          expectEqual (Ok 0o444) (fileMode dst),
          expectEqual (Ok "a") (readFile dst),
        ]
      _ => fail "setup failed")

test "copyFile over an existing file keeps the mode that file had" = withScratchDir
  (dir =>
    let src = join dir "a.sh"
    let dst = join dir "b.txt"
    match (writeFile src "new", setFileMode src 0o755, writeFile dst "old")
      (Ok _, Ok _, Ok _) => match (setFileMode dst 0o640, copyFile src dst)
        (Ok _, Ok _) => expectAll [
          expectEqual (Ok 0o640) (fileMode dst),
          expectEqual (Ok "new") (readFile dst),
        ]
        _ => fail "copy failed"
      _ => fail "setup failed")

test "copyFile of a missing source leaves no destination behind" = withScratchDir
  (dir =>
    let dst = join dir "b.txt"
    expectAll [
      expectEqual "ENOENT" (ioCode (copyFile (join dir "absent") dst)),
      expectFalse (pathEntryExists dst),
    ])

test "copyTree keeps the permission bits of the files it copies" = withScratchDir
  (dir =>
    let src = join dir "src"
    let dst = join dir "dst"
    match makeDirAll (join src "bin")
      Err e => fail "setup failed: \{e}"
      Ok _ =>
        let tool = join src "bin/tool"
        let note = join src "note.txt"
        match (writeFile tool "t", writeFile note "n", setFileMode tool 0o755)
          (Ok _, Ok _, Ok _) => match copyTree src dst
            Err e => fail "copyTree failed: \{e}"
            Ok _ => expectAll [
              expectEqual (Ok 0o755) (fileMode (join dst "bin/tool")),
              expectEqual (fileMode note) (fileMode (join dst "note.txt")),
            ]
          _ => fail "setup failed")
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "copyFile" false) (mem "copyTree" false) (mem "errCode" false) (mem "makeDirAll" false) (mem "stat" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false))))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "expectWithin" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "codeOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "codeOf" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "codeOf" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "ioCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "ioCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "ioCode" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "code"))
(DTypeSig false "mtimeOf" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Float")))))
(DFunDef false "mtimeOf" ((PVar "path")) (EApp (EApp (EVar "map") (ELam ((PTuple PWild PWild PWild (PVar "m"))) (EVar "m"))) (EApp (EVar "statFile") (EVar "path"))))
(DTypeSig false "microsecond" (TyCon "Float"))
(DFunDef false "microsecond" () (ELit (LFloat 1e-06)))
(DTest false "a time with a fraction is read back as it was set" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.25))) (EApp (EVar "mtimeOf") (EVar "file"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "m"))) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.25))) (EVar "m")) (EVar "microsecond"))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))))))
(DTest false "a whole time is read back as it was set" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.0))) (EApp (EVar "mtimeOf") (EVar "file"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "m"))) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.0))) (EVar "m")) (EVar "microsecond"))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))))))
(DTest false "the time zero and a time before the present are read back" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 0.0))) (EApp (EVar "mtimeOf") (EVar "file"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "zero"))) () (EMatch (ETuple (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 86400.5))) (EApp (EVar "mtimeOf") (EVar "file"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "day"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 0.0))) (EVar "zero")) (EVar "microsecond")) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 86400.5))) (EVar "day")) (EVar "microsecond"))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "second set failed")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "first set failed"))))))))))))
(DTest false "two files written in turn and given times half a second apart compare as older and newer" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "older") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "older.txt")))) (DoLet false false (PVar "newer") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "newer.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "older")) (ELit (LString "a"))) (EApp (EApp (EVar "writeFile") (EVar "newer")) (ELit (LString "b")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "olderSet") (EApp (EApp (EVar "setModifiedTime") (EVar "older")) (ELit (LFloat 1700000000.25)))) (DoLet false false (PVar "newerSet") (EApp (EApp (EVar "setModifiedTime") (EVar "newer")) (ELit (LFloat 1700000000.75)))) (DoExpr (EMatch (ETuple (EVar "olderSet") (EVar "newerSet")) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (ETuple (EApp (EVar "mtimeOf") (EVar "older")) (EApp (EVar "mtimeOf") (EVar "newer"))) (arm (PTuple (PCon "Ok" (PVar "a")) (PCon "Ok" (PVar "b"))) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EBinOp "<" (EVar "a") (EVar "b"))) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 0.5))) (EBinOp "-" (EVar "b") (EVar "a"))) (EVar "microsecond"))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "statFile failed")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setModifiedTime failed")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "fs.stat carries the same time as statFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.5))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "stat") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "stat failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "st")) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.5))) (EFieldAccess (EVar "st") "mtime")) (EVar "microsecond")))))))))))))
(DTest false "setModifiedTime on a directory sets the directory's time" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EVar "setModifiedTime") (EVar "dir")) (ELit (LFloat 1700000000.5))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "mtimeOf") (EVar "dir")) (arm (PCon "Ok" (PVar "m")) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.5))) (EVar "m")) (EVar "microsecond"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))))
(DTest false "setModifiedTime on a missing path is ENOENT" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (ELit (LFloat 1700000000.0))))))))
(DTest false "a negative time and a time that is not finite are refused and leave the time as it was" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.25)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "negative") (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (EUnOp "-" (ELit (LFloat 1.0)))))) (DoLet false false (PVar "notANumber") (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))))) (DoLet false false (PVar "infinite") (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))))) (DoLet false false (PVar "negativeInfinite") (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))) (DoExpr (EMatch (EApp (EVar "mtimeOf") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "m")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EVar "negative")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EVar "notANumber")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EVar "infinite")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EVar "negativeInfinite")) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.25))) (EVar "m")) (EVar "microsecond"))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "createSymlink then readLink gives a relative target back" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "sub/f.txt"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "sub/f.txt")))) (EApp (EVar "readLink") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EVar "link"))))))))))))
(DTest false "createSymlink then readLink gives an absolute target back" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (EVar "dir")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "dir"))) (EApp (EVar "readLink") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EVar "link"))))))))))))
(DTest false "a link to a path that does not exist reads back and is a link" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "no/such/target"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "no/such/target")))) (EApp (EVar "readLink") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "link"))) (EApp (EVar "expectTrue") (EApp (EVar "pathEntryExists") (EVar "link"))))))))))))
(DTest false "a target of 300 characters comes back whole" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoLet false false (PVar "target") (EApp (EApp (EVar "repeat") (ELit (LInt 300))) (ELit (LString "x")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "target"))) (EApp (EVar "readLink") (EVar "link"))))))))))
(DTest false "a target of 1000 characters comes back whole" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoLet false false (PVar "target") (EBinOp "++" (ELit (LString "d/")) (EApp (EApp (EVar "repeat") (ELit (LInt 998))) (ELit (LString "y"))))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "target"))) (EApp (EVar "readLink") (EVar "link"))))))))))
(DTest false "a target with a space and a non-ASCII character comes back whole" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoLet false false (PVar "target") (ELit (LString "my dir/café ✓.txt"))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "target"))) (EApp (EVar "readLink") (EVar "link"))))))))))
(DTest false "a link reads through to the file it names" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "contents"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "f.txt"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "contents")))) (EApp (EVar "readFile") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "f.txt")))) (EApp (EVar "readLink") (EVar "link"))))))))))))))
(DTest false "setModifiedTime on a link sets the time of what it names" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (EApp (EApp (EVar "createSymlink") (ELit (LString "f.txt"))) (EVar "link"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (EApp (EApp (EVar "setModifiedTime") (EVar "link")) (ELit (LFloat 1700000000.5))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "mtimeOf") (EVar "file")) (arm (PCon "Ok" (PVar "m")) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.5))) (EVar "m")) (EVar "microsecond"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "createSymlink onto an existing file is EEXIST and leaves the file as it was" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "kept"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "createSymlink") (ELit (LString "elsewhere"))) (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "kept")))) (EApp (EVar "readFile") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "file"))))))))))))
(DTest false "createSymlink onto an existing link is EEXIST and leaves the link as it was" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "first"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "createSymlink") (ELit (LString "second"))) (EVar "link")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "first")))) (EApp (EVar "readLink") (EVar "link"))))))))))))
(DTest false "createSymlink onto an existing directory is EEXIST" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "createSymlink") (ELit (LString "elsewhere"))) (EVar "dir")))))))
(DTest false "createSymlink in a directory that is not there is ENOENT" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "createSymlink") (ELit (LString "t"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "no/such/l")))))))))
(DTest false "readLink of a regular file is EINVAL" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "readLink") (EVar "file")))))))))))
(DTest false "readLink of a directory is EINVAL" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "readLink") (EVar "dir")))))))
(DTest false "readLink of a missing path is ENOENT" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "readLink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))))))))
(DTest false "copyFile gives the copy the permission bits of its source" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "run.sh")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "copy.sh")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "src")) (ELit (LString "#!/bin/sh\n"))) (EApp (EApp (EVar "setFileMode") (EVar "src")) (ELit (LInt 493)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "copyFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EVar "dst"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "#!/bin/sh\n")))) (EApp (EVar "readFile") (EVar "dst")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "copyFile of a read-only file gives a read-only copy" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "b.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "src")) (ELit (LString "a"))) (EApp (EApp (EVar "setFileMode") (EVar "src")) (ELit (LInt 292)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "copyFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 292)))) (EApp (EVar "fileMode") (EVar "dst"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "a")))) (EApp (EVar "readFile") (EVar "dst")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "copyFile over an existing file keeps the mode that file had" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.sh")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "b.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "src")) (ELit (LString "new"))) (EApp (EApp (EVar "setFileMode") (EVar "src")) (ELit (LInt 493))) (EApp (EApp (EVar "writeFile") (EVar "dst")) (ELit (LString "old")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (ETuple (EApp (EApp (EVar "setFileMode") (EVar "dst")) (ELit (LInt 416))) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 416)))) (EApp (EVar "fileMode") (EVar "dst"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "new")))) (EApp (EVar "readFile") (EVar "dst")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "copy failed")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "copyFile of a missing source leaves no destination behind" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "b.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EApp (EVar "copyFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (EVar "dst")))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "dst"))))))))))
(DTest false "copyTree keeps the permission bits of the files it copies" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "src")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dst")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "bin")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "tool") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "bin/tool")))) (DoLet false false (PVar "note") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "note.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "tool")) (ELit (LString "t"))) (EApp (EApp (EVar "writeFile") (EVar "note")) (ELit (LString "n"))) (EApp (EApp (EVar "setFileMode") (EVar "tool")) (ELit (LInt 493)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "copyTree failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EApp (EApp (EVar "join") (EVar "dst")) (ELit (LString "bin/tool"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "fileMode") (EVar "note"))) (EApp (EVar "fileMode") (EApp (EApp (EVar "join") (EVar "dst")) (ELit (LString "note.txt")))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "copyFile" false) (mem "copyTree" false) (mem "errCode" false) (mem "makeDirAll" false) (mem "stat" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false))))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "expectWithin" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "codeOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "codeOf" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "codeOf" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "ioCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "ioCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "ioCode" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "code"))
(DTypeSig false "mtimeOf" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Float")))))
(DFunDef false "mtimeOf" ((PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild PWild PWild (PVar "m"))) (EVar "m"))) (EApp (EVar "statFile") (EVar "path"))))
(DTypeSig false "microsecond" (TyCon "Float"))
(DFunDef false "microsecond" () (ELit (LFloat 1e-06)))
(DTest false "a time with a fraction is read back as it was set" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.25))) (EApp (EVar "mtimeOf") (EVar "file"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "m"))) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.25))) (EVar "m")) (EVar "microsecond"))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))))))
(DTest false "a whole time is read back as it was set" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.0))) (EApp (EVar "mtimeOf") (EVar "file"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "m"))) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.0))) (EVar "m")) (EVar "microsecond"))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))))))
(DTest false "the time zero and a time before the present are read back" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 0.0))) (EApp (EVar "mtimeOf") (EVar "file"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "zero"))) () (EMatch (ETuple (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 86400.5))) (EApp (EVar "mtimeOf") (EVar "file"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PVar "day"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 0.0))) (EVar "zero")) (EVar "microsecond")) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 86400.5))) (EVar "day")) (EVar "microsecond"))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "second set failed")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "first set failed"))))))))))))
(DTest false "two files written in turn and given times half a second apart compare as older and newer" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "older") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "older.txt")))) (DoLet false false (PVar "newer") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "newer.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "older")) (ELit (LString "a"))) (EApp (EApp (EVar "writeFile") (EVar "newer")) (ELit (LString "b")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "olderSet") (EApp (EApp (EVar "setModifiedTime") (EVar "older")) (ELit (LFloat 1700000000.25)))) (DoLet false false (PVar "newerSet") (EApp (EApp (EVar "setModifiedTime") (EVar "newer")) (ELit (LFloat 1700000000.75)))) (DoExpr (EMatch (ETuple (EVar "olderSet") (EVar "newerSet")) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (ETuple (EApp (EVar "mtimeOf") (EVar "older")) (EApp (EVar "mtimeOf") (EVar "newer"))) (arm (PTuple (PCon "Ok" (PVar "a")) (PCon "Ok" (PVar "b"))) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EBinOp "<" (EVar "a") (EVar "b"))) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 0.5))) (EBinOp "-" (EVar "b") (EVar "a"))) (EVar "microsecond"))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "statFile failed")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setModifiedTime failed")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "fs.stat carries the same time as statFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.5))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "stat") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "stat failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "st")) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.5))) (EFieldAccess (EVar "st") "mtime")) (EVar "microsecond")))))))))))))
(DTest false "setModifiedTime on a directory sets the directory's time" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EVar "setModifiedTime") (EVar "dir")) (ELit (LFloat 1700000000.5))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "mtimeOf") (EVar "dir")) (arm (PCon "Ok" (PVar "m")) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.5))) (EVar "m")) (EVar "microsecond"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))))
(DTest false "setModifiedTime on a missing path is ENOENT" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (ELit (LFloat 1700000000.0))))))))
(DTest false "a negative time and a time that is not finite are refused and leave the time as it was" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (ELit (LFloat 1700000000.25)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBlock (DoLet false false (PVar "negative") (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (EUnOp "-" (ELit (LFloat 1.0)))))) (DoLet false false (PVar "notANumber") (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))))) (DoLet false false (PVar "infinite") (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))))) (DoLet false false (PVar "negativeInfinite") (EApp (EVar "codeOf") (EApp (EApp (EVar "setModifiedTime") (EVar "file")) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))) (DoExpr (EMatch (EApp (EVar "mtimeOf") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "m")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EVar "negative")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EVar "notANumber")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EVar "infinite")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EVar "negativeInfinite")) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.25))) (EVar "m")) (EVar "microsecond"))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "createSymlink then readLink gives a relative target back" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "sub/f.txt"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "sub/f.txt")))) (EApp (EVar "readLink") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EVar "link"))))))))))))
(DTest false "createSymlink then readLink gives an absolute target back" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (EVar "dir")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "dir"))) (EApp (EVar "readLink") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EVar "link"))))))))))))
(DTest false "a link to a path that does not exist reads back and is a link" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "no/such/target"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "no/such/target")))) (EApp (EVar "readLink") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "link"))) (EApp (EVar "expectTrue") (EApp (EVar "pathEntryExists") (EVar "link"))))))))))))
(DTest false "a target of 300 characters comes back whole" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoLet false false (PVar "target") (EApp (EApp (EVar "repeat") (ELit (LInt 300))) (ELit (LString "x")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "target"))) (EApp (EVar "readLink") (EVar "link"))))))))))
(DTest false "a target of 1000 characters comes back whole" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoLet false false (PVar "target") (EBinOp "++" (ELit (LString "d/")) (EApp (EApp (EVar "repeat") (ELit (LInt 998))) (ELit (LString "y"))))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "target"))) (EApp (EVar "readLink") (EVar "link"))))))))))
(DTest false "a target with a space and a non-ASCII character comes back whole" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoLet false false (PVar "target") (ELit (LString "my dir/café ✓.txt"))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "target"))) (EApp (EVar "readLink") (EVar "link"))))))))))
(DTest false "a link reads through to the file it names" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "contents"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "f.txt"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "createSymlink failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "contents")))) (EApp (EVar "readFile") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "f.txt")))) (EApp (EVar "readLink") (EVar "link"))))))))))))))
(DTest false "setModifiedTime on a link sets the time of what it names" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (EApp (EApp (EVar "createSymlink") (ELit (LString "f.txt"))) (EVar "link"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (EApp (EApp (EVar "setModifiedTime") (EVar "link")) (ELit (LFloat 1700000000.5))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setModifiedTime failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "mtimeOf") (EVar "file")) (arm (PCon "Ok" (PVar "m")) () (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1700000000.5))) (EVar "m")) (EVar "microsecond"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "statFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "createSymlink onto an existing file is EEXIST and leaves the file as it was" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "kept"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "createSymlink") (ELit (LString "elsewhere"))) (EVar "file")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "kept")))) (EApp (EVar "readFile") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "file"))))))))))))
(DTest false "createSymlink onto an existing link is EEXIST and leaves the link as it was" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "l")))) (DoExpr (EMatch (EApp (EApp (EVar "createSymlink") (ELit (LString "first"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "createSymlink") (ELit (LString "second"))) (EVar "link")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "first")))) (EApp (EVar "readLink") (EVar "link"))))))))))))
(DTest false "createSymlink onto an existing directory is EEXIST" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "createSymlink") (ELit (LString "elsewhere"))) (EVar "dir")))))))
(DTest false "createSymlink in a directory that is not there is ENOENT" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "createSymlink") (ELit (LString "t"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "no/such/l")))))))))
(DTest false "readLink of a regular file is EINVAL" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "readLink") (EVar "file")))))))))))
(DTest false "readLink of a directory is EINVAL" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "readLink") (EVar "dir")))))))
(DTest false "readLink of a missing path is ENOENT" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "readLink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))))))))
(DTest false "copyFile gives the copy the permission bits of its source" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "run.sh")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "copy.sh")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "src")) (ELit (LString "#!/bin/sh\n"))) (EApp (EApp (EVar "setFileMode") (EVar "src")) (ELit (LInt 493)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "copyFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EVar "dst"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "#!/bin/sh\n")))) (EApp (EVar "readFile") (EVar "dst")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "copyFile of a read-only file gives a read-only copy" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "b.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "src")) (ELit (LString "a"))) (EApp (EApp (EVar "setFileMode") (EVar "src")) (ELit (LInt 292)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "copyFile failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 292)))) (EApp (EVar "fileMode") (EVar "dst"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "a")))) (EApp (EVar "readFile") (EVar "dst")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "copyFile over an existing file keeps the mode that file had" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.sh")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "b.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "src")) (ELit (LString "new"))) (EApp (EApp (EVar "setFileMode") (EVar "src")) (ELit (LInt 493))) (EApp (EApp (EVar "writeFile") (EVar "dst")) (ELit (LString "old")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (ETuple (EApp (EApp (EVar "setFileMode") (EVar "dst")) (ELit (LInt 416))) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst"))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 416)))) (EApp (EVar "fileMode") (EVar "dst"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "new")))) (EApp (EVar "readFile") (EVar "dst")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "copy failed")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "copyFile of a missing source leaves no destination behind" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "b.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EApp (EVar "copyFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (EVar "dst")))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "dst"))))))))))
(DTest false "copyTree keeps the permission bits of the files it copies" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "src")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dst")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "bin")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "tool") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "bin/tool")))) (DoLet false false (PVar "note") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "note.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "tool")) (ELit (LString "t"))) (EApp (EApp (EVar "writeFile") (EVar "note")) (ELit (LString "n"))) (EApp (EApp (EVar "setFileMode") (EVar "tool")) (ELit (LInt 493)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EMatch (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "copyTree failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EApp (EApp (EVar "join") (EVar "dst")) (ELit (LString "bin/tool"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "fileMode") (EVar "note"))) (EApp (EVar "fileMode") (EApp (EApp (EVar "join") (EVar "dst")) (ELit (LString "note.txt")))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))))))
