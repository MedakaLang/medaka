# META
source_lines=273
stages=DESUGAR,MARK
# SOURCE
-- Tests for the tree helpers of `stdlib/fs.mdk` and the file externs behind
-- them (`isSymlink`, `setFileMode`, `makeTempDir`).
--
-- Nothing here makes a symbolic link or starts a process, so the file runs
-- under `medaka test --engines vm` as well as natively. The tests that need
-- a link are in `stdlib/fs_links_test.mdk`.

import fs.{
  errCode, isDir, makeDirAll, removeTree, walkFiles, walkFilesLenient,
  withTempDir
}
import io_error.{IoError, Kind(..), toHostText}
import path.{basename, join}
import string.{startsWith}
import test.{
  expectAll,
  expectEqual,
  expectFalse,
  expectNotEqual,
  expectTrue,
  fail,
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

-- An `fs` result with its error as the host spells one, so a row pins the
-- code, the subject and the message together.
text : Result IoError a -> Result String a
text result = mapErr toHostText result

-- What each error is and which path it is about. The message is the host's
-- own, so it is not compared.
aboutEach : List IoError -> List (Kind, Option String)
aboutEach errors = map (e => (e.kind, e.subject)) errors

-- `a.txt`, `sub/b.txt` and `locked/c.txt`, with `locked` at mode 0.
buildMessyTree : String -> <FileRead, FileWrite> Result String Unit
buildMessyTree root = do
  () <- mapErr display (makeDirAll (join root "sub"))
  () <- mapErr display (makeDirAll (join root "locked"))
  () <- writeFile (join root "a.txt") "a"
  () <- writeFile (join root "sub/b.txt") "b"
  () <- writeFile (join root "locked/c.txt") "c"
  setFileMode (join root "locked") 0

-- The errors about `buildMessyTree`'s `locked`: a run that may search a
-- directory at mode 0 (root) gets none, any other run the denial.
lockedNotes : String -> <FileRead> List (Kind, Option String)
lockedNotes root =
  let locked = join root "locked"
  match listDir locked
    Err _ => [(PermissionDenied, Some locked)]
    Ok _ => []

-- The files below `locked` that the same run finds.
lockedFiles : String -> <FileRead> List String
lockedFiles root = match lockedNotes root
  [] => [join root "locked/c.txt"]
  _ => []

test "walkFilesLenient lists files in walkFiles order and reports a directory it cannot read" = withScratchDir
  (dir => match buildMessyTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ =>
      let (files, errors) = walkFilesLenient dir
      expectAll [
        expectEqual
          ([join dir "a.txt"] ++ lockedFiles dir ++ [join dir "sub/b.txt"])
          files,
        expectEqual (lockedNotes dir) (aboutEach errors),
      ])

test "walkFilesLenient finds what walkFiles finds in a tree with nothing wrong" = withScratchDir
  (dir => match makeDirAll (join dir "sub/deep")
    Err e => fail "setup failed: \{e}"
    Ok _ => match writeFile (join dir "sub/deep/c.txt") "c"
      Err e => fail "setup failed: \{e}"
      Ok _ => match writeFile (join dir "z.txt") "z"
        Err e => fail "setup failed: \{e}"
        Ok _ =>
          expectEqual
            (map (files => (files, [])) (walkFiles dir))
            (Ok (walkFilesLenient dir)))

test "walkFilesLenient of a root it cannot read gives no files and one error" = withScratchDir
  (dir =>
    let missing = join dir "absent"
    let plain = join dir "plain"
    match writeFile plain "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual
          ([], [(NotFound, Some missing)])
          (mapSnd aboutEach (walkFilesLenient missing)),
        expectEqual
          ([], [(NotADirectory, Some plain)])
          (mapSnd aboutEach (walkFilesLenient plain)),
      ])

mapSnd : (b -> c) -> (a, b) -> (a, c)
mapSnd f (x, y) = (x, f y)

test "walkFilesLenient of an empty directory finds nothing" =
  withScratchDir (dir => expectEqual ([], []) (walkFilesLenient dir))

test "removeTree removes a tree that holds a directory at mode 0 and is Ok for a path already gone" = withScratchDir
  (dir =>
    let tree = join dir "tree"
    match makeDirAll tree
      Err e => fail "setup failed: \{e}"
      Ok _ => match buildMessyTree tree
        Err e => fail "setup failed: \{e}"
        Ok _ => expectAll [
          expectEqual (Ok ()) (removeTree tree),
          expectFalse (pathEntryExists tree),
          expectEqual (Ok ()) (removeTree tree),
          expectEqual (Ok ()) (removeTree (join dir "never-made")),
        ])

test "removeTree removes a plain file and an empty directory" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    let empty = join dir "empty"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => match makeDir empty
        Err e => fail "setup failed: \{e}"
        Ok _ => expectAll [
          expectEqual (Ok ()) (removeTree file),
          expectEqual (Ok ()) (removeTree empty),
          expectEqual (Ok []) (listDir dir),
        ])

test "removeTree refuses an empty, a root, a relative and a dotted path and removes nothing" = withScratchDir
  (dir =>
    let file = join dir "keep.txt"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual
          (Err "EINVAL: removeTree: the path is empty")
          (text (removeTree "")),
        expectEqual
          (Err "EINVAL: removeTree: refusing the root directory")
          (text (removeTree "/")),
        expectEqual
          (Err "EINVAL: removeTree: refusing the root directory")
          (text (removeTree "//")),
        expectEqual
          (Err "EINVAL: removeTree: keep.txt is not an absolute path")
          (text (removeTree "keep.txt")),
        expectEqual "EINVAL" (ioCode (removeTree (dir ++ "/x/../keep.txt"))),
        expectEqual "EINVAL" (ioCode (removeTree (dir ++ "/."))),
        expectEqual (Ok "x") (readFile file),
      ])

test "withTempDir gives the function a new directory and removes it afterwards" =
  let seen = Ref ""
  let outcome = withTempDir "medaka-fs-test-" (dir =>
    seen := dir
    (
      startsWith "medaka-fs-test-" (basename dir),
      isDir dir,
      writeFile (join dir "f.txt") "x",
      readFile (join dir "f.txt"),
    ))
  expectAll [
    expectEqual (Ok (True, Ok True, Ok (), Ok "x")) outcome,
    expectFalse (pathEntryExists !seen),
  ]

test "withTempDir removes the directory when the function returns an Err of its own" =
  let seen = Ref ""
  let outcome = withTempDir "medaka-fs-test-" (dir =>
    seen := dir
    let result : Result String Int = Err "mine"
    result)
  expectAll [
    expectEqual (Ok (Err "mine")) outcome,
    expectNotEqual "" !seen,
    expectFalse (pathEntryExists !seen),
  ]

test "withTempDir removes what the function left in the directory, a directory at mode 0 included" =
  let seen = Ref ""
  let outcome = withTempDir "medaka-fs-test-" (dir =>
    seen := dir
    buildMessyTree dir)
  expectAll [
    expectEqual (Ok (Ok ())) outcome,
    expectFalse (pathEntryExists !seen),
  ]

test "withTempDir with a prefix holding a slash is an Err and runs nothing" =
  let ran = Ref False
  let outcome = withTempDir "a/b" (_ =>
    ran := True
    1)
  expectAll [
    expectEqual (Err InvalidInput) (mapErr (e => e.kind) outcome),
    expectFalse !ran,
  ]

test "isSymlink is Ok False for a file and a directory and an Err for a missing path" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual (Ok False) (isSymlink file),
        expectEqual (Ok False) (isSymlink dir),
        expectEqual "ENOENT" (codeOf (isSymlink (join dir "absent"))),
        expectEqual "ENOENT" (codeOf (isSymlink "")),
        expectEqual "EINVAL" (codeOf (isSymlink (file ++ "\0"))),
      ])

test "makeTempDir makes a new private directory under the prefix each time" =
  match (makeTempDir "medaka-fs-test-", makeTempDir "medaka-fs-test-")
    (Ok first, Ok second) => expectAll [
      expectNotEqual first second,
      expectTrue (startsWith "/" first),
      expectTrue (startsWith "medaka-fs-test-" (basename first)),
      expectEqual (Ok True) (isDir first),
      expectEqual (Ok 0o700) (fileMode first),
      expectEqual (Ok []) (listDir first),
      expectEqual (Ok ()) (removeTree first),
      expectEqual (Ok ()) (removeTree second),
    ]
    _ => fail "makeTempDir failed"

test "makeTempDir refuses a prefix with a slash or a NUL" = expectAll [
  expectEqual "EINVAL" (codeOf (makeTempDir "a/b")),
  expectEqual "EINVAL" (codeOf (makeTempDir "/")),
  expectEqual "EINVAL" (codeOf (makeTempDir "a\0b")),
]

test "setFileMode sets the permission bits of a file and of a directory" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual (Ok ()) (setFileMode file 0o640),
        expectEqual (Ok 0o640) (fileMode file),
        expectEqual (Ok ()) (setFileMode file 0o755),
        expectEqual (Ok 0o755) (fileMode file),
        expectEqual (Ok ()) (setFileMode file 0o4755),
        expectEqual (Ok 0o4755) (fileMode file),
        expectEqual (Ok ()) (setFileMode dir 0o750),
        expectEqual (Ok 0o750) (fileMode dir),
        expectEqual (Ok ()) (setFileMode dir 0o700),
      ])

test "setFileMode refuses a mode outside 0 to 4095 and a path that is not there" = withScratchDir
  (dir =>
    let file = join dir "f.txt"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual "EINVAL" (codeOf (setFileMode file 4096)),
        expectEqual "EINVAL" (codeOf (setFileMode file (-1))),
        expectEqual "ENOENT" (codeOf (setFileMode (join dir "absent") 0o600)),
        expectEqual "EINVAL" (codeOf (setFileMode (file ++ "\0") 0o600)),
      ])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false) (mem "makeDirAll" false) (mem "removeTree" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "toHostText" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "join" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "expectTrue" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "codeOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "codeOf" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "codeOf" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "ioCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "ioCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "ioCode" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "code"))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "text" ((PVar "result")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "result")))
(DTypeSig false "aboutEach" (TyFun (TyApp (TyCon "List") (TyCon "IoError")) (TyApp (TyCon "List") (TyTuple (TyCon "Kind") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "aboutEach" ((PVar "errors")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "subject")))) (EVar "errors")))
(DTypeSig false "buildMessyTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildMessyTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked/c.txt")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "setFileMode") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked")))) (ELit (LInt 0))))))))))))))))))))))))
(DTypeSig false "lockedNotes" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "Kind") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "lockedNotes" ((PVar "root")) (EBlock (DoLet false false (PVar "locked") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked")))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "locked")) (arm (PCon "Err" PWild) () (EListLit (ETuple (EVar "PermissionDenied") (EApp (EVar "Some") (EVar "locked"))))) (arm (PCon "Ok" PWild) () (EListLit))))))
(DTypeSig false "lockedFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lockedFiles" ((PVar "root")) (EMatch (EApp (EVar "lockedNotes") (EVar "root")) (arm (PList) () (EListLit (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked/c.txt"))))) (arm PWild () (EListLit))))
(DTest false "walkFilesLenient lists files in walkFiles order and reports a directory it cannot read" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildMessyTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PTuple (PVar "files") (PVar "errors")) (EApp (EVar "walkFilesLenient") (EVar "dir"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt")))) (EApp (EVar "lockedFiles") (EVar "dir"))) (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/b.txt")))))) (EVar "files")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "lockedNotes") (EVar "dir"))) (EApp (EVar "aboutEach") (EVar "errors"))))))))))))
(DTest false "walkFilesLenient finds what walkFiles finds in a tree with nothing wrong" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/deep")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/deep/c.txt")))) (ELit (LString "c"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "z.txt")))) (ELit (LString "z"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "files")) (ETuple (EVar "files") (EListLit)))) (EApp (EVar "walkFiles") (EVar "dir")))) (EApp (EVar "Ok") (EApp (EVar "walkFilesLenient") (EVar "dir")))))))))))))
(DTest false "walkFilesLenient of a root it cannot read gives no files and one error" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "plain")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "plain")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ETuple (EVar "NotFound") (EApp (EVar "Some") (EVar "missing")))))) (EApp (EApp (EVar "mapSnd") (EVar "aboutEach")) (EApp (EVar "walkFilesLenient") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ETuple (EVar "NotADirectory") (EApp (EVar "Some") (EVar "plain")))))) (EApp (EApp (EVar "mapSnd") (EVar "aboutEach")) (EApp (EVar "walkFilesLenient") (EVar "plain")))))))))))))
(DTypeSig false "mapSnd" (TyFun (TyFun (TyVar "b") (TyVar "c")) (TyFun (TyTuple (TyVar "a") (TyVar "b")) (TyTuple (TyVar "a") (TyVar "c")))))
(DFunDef false "mapSnd" ((PVar "f") (PTuple (PVar "x") (PVar "y"))) (ETuple (EVar "x") (EApp (EVar "f") (EVar "y"))))
(DTest false "walkFilesLenient of an empty directory finds nothing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (EApp (EVar "walkFilesLenient") (EVar "dir"))))))
(DTest false "removeTree removes a tree that holds a directory at mode 0 and is Ok for a path already gone" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "tree") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "buildMessyTree") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "never-made"))))))))))))))))
(DTest false "removeTree removes a plain file and an empty directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "empty") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "empty")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "makeDir") (EVar "empty")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "empty"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "dir"))))))))))))))
(DTest false "removeTree refuses an empty, a root, a relative and a dotted path and removes nothing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "keep.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: the path is empty")))) (EApp (EVar "text") (EApp (EVar "removeTree") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: refusing the root directory")))) (EApp (EVar "text") (EApp (EVar "removeTree") (ELit (LString "/"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: refusing the root directory")))) (EApp (EVar "text") (EApp (EVar "removeTree") (ELit (LString "//"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: keep.txt is not an absolute path")))) (EApp (EVar "text") (EApp (EVar "removeTree") (ELit (LString "keep.txt"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "ioCode") (EApp (EVar "removeTree") (EBinOp "++" (EVar "dir") (ELit (LString "/x/../keep.txt")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "ioCode") (EApp (EVar "removeTree") (EBinOp "++" (EVar "dir") (ELit (LString "/.")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "x")))) (EApp (EVar "readFile") (EVar "file"))))))))))))
(DTest false "withTempDir gives the function a new directory and removes it afterwards" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoExpr (ETuple (EApp (EApp (EVar "startsWith") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "basename") (EVar "dir"))) (EApp (EVar "isDir") (EVar "dir")) (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (ELit (LString "x"))) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EApp (EVar "Ok") (EVar "True")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Ok") (ELit (LString "x")))))) (EVar "outcome")) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir removes the directory when the function returns an Err of its own" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoLet false false (PVar "result") (EAnnot (EApp (EVar "Err") (ELit (LString "mine"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))) (DoExpr (EVar "result")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Err") (ELit (LString "mine"))))) (EVar "outcome")) (EApp (EApp (EVar "expectNotEqual") (ELit (LString ""))) (EUnOp "!" (EVar "seen"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir removes what the function left in the directory, a directory at mode 0 included" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoExpr (EApp (EVar "buildMessyTree") (EVar "dir"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (ELit LUnit)))) (EVar "outcome")) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir with a prefix holding a slash is an Err and runs nothing" (EBlock (DoLet false false (PVar "ran") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "a/b"))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ran")) (EVar "True"))) (DoExpr (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidInput"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EVar "outcome"))) (EApp (EVar "expectFalse") (EUnOp "!" (EVar "ran"))))))))
(DTest false "isSymlink is Ok False for a file and a directory and an Err for a missing path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (EBinOp "++" (EVar "file") (ELit (LString "\0")))))))))))))))
(DTest false "makeTempDir makes a new private directory under the prefix each time" (EMatch (ETuple (EApp (EVar "makeTempDir") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "makeTempDir") (ELit (LString "medaka-fs-test-")))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "first"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "basename") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 448)))) (EApp (EVar "fileMode") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "second")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "makeTempDir failed"))))))
(DTest false "makeTempDir refuses a prefix with a slash or a NUL" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "a/b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "/"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "a\0b"))))))))
(DTest false "setFileMode sets the permission bits of a file and of a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 416)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 416)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 493)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 2541)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 2541)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "dir")) (ELit (LInt 488)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 488)))) (EApp (EVar "fileMode") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "dir")) (ELit (LInt 448)))))))))))))
(DTest false "setFileMode refuses a mode outside 0 to 4095 and a path that is not there" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 4096))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EVar "file")) (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (ELit (LInt 384))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EBinOp "++" (EVar "file") (ELit (LString "\0")))) (ELit (LInt 384))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false) (mem "makeDirAll" false) (mem "removeTree" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "toHostText" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "join" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "expectTrue" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "codeOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "codeOf" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "codeOf" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "ioCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "ioCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "ioCode" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "code"))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "text" ((PVar "result")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "result")))
(DTypeSig false "aboutEach" (TyFun (TyApp (TyCon "List") (TyCon "IoError")) (TyApp (TyCon "List") (TyTuple (TyCon "Kind") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "aboutEach" ((PVar "errors")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "subject")))) (EVar "errors")))
(DTypeSig false "buildMessyTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildMessyTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked/c.txt")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "setFileMode") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked")))) (ELit (LInt 0))))))))))))))))))))))))
(DTypeSig false "lockedNotes" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyTuple (TyCon "Kind") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "lockedNotes" ((PVar "root")) (EBlock (DoLet false false (PVar "locked") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked")))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "locked")) (arm (PCon "Err" PWild) () (EListLit (ETuple (EVar "PermissionDenied") (EApp (EVar "Some") (EVar "locked"))))) (arm (PCon "Ok" PWild) () (EListLit))))))
(DTypeSig false "lockedFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lockedFiles" ((PVar "root")) (EMatch (EApp (EVar "lockedNotes") (EVar "root")) (arm (PList) () (EListLit (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "locked/c.txt"))))) (arm PWild () (EListLit))))
(DTest false "walkFilesLenient lists files in walkFiles order and reports a directory it cannot read" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildMessyTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PTuple (PVar "files") (PVar "errors")) (EApp (EVar "walkFilesLenient") (EVar "dir"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt")))) (EApp (EVar "lockedFiles") (EVar "dir"))) (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/b.txt")))))) (EVar "files")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "lockedNotes") (EVar "dir"))) (EApp (EVar "aboutEach") (EVar "errors"))))))))))))
(DTest false "walkFilesLenient finds what walkFiles finds in a tree with nothing wrong" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/deep")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/deep/c.txt")))) (ELit (LString "c"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "z.txt")))) (ELit (LString "z"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "files")) (ETuple (EVar "files") (EListLit)))) (EApp (EVar "walkFiles") (EVar "dir")))) (EApp (EVar "Ok") (EApp (EVar "walkFilesLenient") (EVar "dir")))))))))))))
(DTest false "walkFilesLenient of a root it cannot read gives no files and one error" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "plain")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "plain")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ETuple (EVar "NotFound") (EApp (EVar "Some") (EVar "missing")))))) (EApp (EApp (EVar "mapSnd") (EVar "aboutEach")) (EApp (EVar "walkFilesLenient") (EVar "missing")))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ETuple (EVar "NotADirectory") (EApp (EVar "Some") (EVar "plain")))))) (EApp (EApp (EVar "mapSnd") (EVar "aboutEach")) (EApp (EVar "walkFilesLenient") (EVar "plain")))))))))))))
(DTypeSig false "mapSnd" (TyFun (TyFun (TyVar "b") (TyVar "c")) (TyFun (TyTuple (TyVar "a") (TyVar "b")) (TyTuple (TyVar "a") (TyVar "c")))))
(DFunDef false "mapSnd" ((PVar "f") (PTuple (PVar "x") (PVar "y"))) (ETuple (EVar "x") (EApp (EVar "f") (EVar "y"))))
(DTest false "walkFilesLenient of an empty directory finds nothing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (EApp (EVar "walkFilesLenient") (EVar "dir"))))))
(DTest false "removeTree removes a tree that holds a directory at mode 0 and is Ok for a path already gone" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "tree") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "buildMessyTree") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "never-made"))))))))))))))))
(DTest false "removeTree removes a plain file and an empty directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "empty") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "empty")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "makeDir") (EMethodRef "empty")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EMethodRef "empty"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "dir"))))))))))))))
(DTest false "removeTree refuses an empty, a root, a relative and a dotted path and removes nothing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "keep.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: the path is empty")))) (EApp (EVar "text") (EApp (EVar "removeTree") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: refusing the root directory")))) (EApp (EVar "text") (EApp (EVar "removeTree") (ELit (LString "/"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: refusing the root directory")))) (EApp (EVar "text") (EApp (EVar "removeTree") (ELit (LString "//"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: keep.txt is not an absolute path")))) (EApp (EVar "text") (EApp (EVar "removeTree") (ELit (LString "keep.txt"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "ioCode") (EApp (EVar "removeTree") (EBinOp "++" (EVar "dir") (ELit (LString "/x/../keep.txt")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "ioCode") (EApp (EVar "removeTree") (EBinOp "++" (EVar "dir") (ELit (LString "/.")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "x")))) (EApp (EVar "readFile") (EVar "file"))))))))))))
(DTest false "withTempDir gives the function a new directory and removes it afterwards" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoExpr (ETuple (EApp (EApp (EVar "startsWith") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "basename") (EVar "dir"))) (EApp (EVar "isDir") (EVar "dir")) (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (ELit (LString "x"))) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EApp (EVar "Ok") (EVar "True")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Ok") (ELit (LString "x")))))) (EVar "outcome")) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir removes the directory when the function returns an Err of its own" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoLet false false (PVar "result") (EAnnot (EApp (EVar "Err") (ELit (LString "mine"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))) (DoExpr (EVar "result")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Err") (ELit (LString "mine"))))) (EVar "outcome")) (EApp (EApp (EVar "expectNotEqual") (ELit (LString ""))) (EUnOp "!" (EVar "seen"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir removes what the function left in the directory, a directory at mode 0 included" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoExpr (EApp (EVar "buildMessyTree") (EVar "dir"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (ELit LUnit)))) (EVar "outcome")) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir with a prefix holding a slash is an Err and runs nothing" (EBlock (DoLet false false (PVar "ran") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "a/b"))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ran")) (EVar "True"))) (DoExpr (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidInput"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EVar "outcome"))) (EApp (EVar "expectFalse") (EUnOp "!" (EVar "ran"))))))))
(DTest false "isSymlink is Ok False for a file and a directory and an Err for a missing path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (EBinOp "++" (EVar "file") (ELit (LString "\0")))))))))))))))
(DTest false "makeTempDir makes a new private directory under the prefix each time" (EMatch (ETuple (EApp (EVar "makeTempDir") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "makeTempDir") (ELit (LString "medaka-fs-test-")))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "first"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "basename") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 448)))) (EApp (EVar "fileMode") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "second")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "makeTempDir failed"))))))
(DTest false "makeTempDir refuses a prefix with a slash or a NUL" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "a/b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "/"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "a\0b"))))))))
(DTest false "setFileMode sets the permission bits of a file and of a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 416)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 416)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 493)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 2541)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 2541)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "dir")) (ELit (LInt 488)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 488)))) (EApp (EVar "fileMode") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "dir")) (ELit (LInt 448)))))))))))))
(DTest false "setFileMode refuses a mode outside 0 to 4095 and a path that is not there" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 4096))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EVar "file")) (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (ELit (LInt 384))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EBinOp "++" (EVar "file") (ELit (LString "\0")))) (ELit (LInt 384))))))))))))))
