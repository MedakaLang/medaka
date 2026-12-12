# META
source_lines=278
stages=DESUGAR,MARK
# SOURCE
-- Tests for the tree helpers of `stdlib/fs.mdk` and the file externs behind
-- them (`isSymlink`, `setFileMode`, `makeTempDir`).
--
-- Nothing here makes a symbolic link or starts a process, so the file runs
-- under `medaka test --engines vm` as well as natively. The tests that need
-- a link are in `stdlib/fs_links_test.mdk`.

import fs.{
  errCode, isDir, mkdirAll, removeTree, walkFiles, walkFilesLenient, withTempDir
}
import path.{basename, joinPath}
import string.{startsWith}
import test.{
  Expectation,
  expectAll,
  expectEqual,
  expectFalse,
  expectNotEqual,
  expectTrue,
  fail,
  pass,
}
import test_process.{withScratchDir}

-- The token a host `Err` opens with, `"Ok"` for a success.
codeOf : Result String a -> String
codeOf (Ok _) = "Ok"
codeOf (Err e) = errCode e

-- `a.txt`, `sub/b.txt` and `locked/c.txt`, with `locked` at mode 0.
buildMessyTree : String -> <FileRead, FileWrite> Result String Unit
buildMessyTree root = do
  () <- mkdirAll (joinPath root "sub")
  () <- mkdirAll (joinPath root "locked")
  () <- writeFile (joinPath root "a.txt") "a"
  () <- writeFile (joinPath root "sub/b.txt") "b"
  () <- writeFile (joinPath root "locked/c.txt") "c"
  setFileMode (joinPath root "locked") 0

-- How each message about `buildMessyTree`'s `locked` opens: a run that may
-- search a directory at mode 0 (root) gets no message, any other run the
-- denial. The text after the code and the path is the host's own.
lockedNotes : String -> <FileRead> List String
lockedNotes root =
  let locked = joinPath root "locked"
  match listDir locked
    Err _ => ["EACCES: \{locked}: "]
    Ok _ => []

-- The files below `locked` that the same run finds.
lockedFiles : String -> <FileRead> List String
lockedFiles root = match lockedNotes root
  [] => [joinPath root "locked/c.txt"]
  _ => []

test "walkFilesLenient lists files in walkFiles order and reports a directory it cannot read" = withScratchDir
  (dir => match buildMessyTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ =>
      let (files, messages) = walkFilesLenient dir
      expectAll [
        expectEqual
          ([joinPath dir "a.txt"]
            ++ lockedFiles dir
            ++ [joinPath dir "sub/b.txt"])
          files,
        eachOpensWith (lockedNotes dir) messages,
      ])

-- One message for each opening, in order, each opening with its own.
eachOpensWith : List String -> List String -> Expectation
eachOpensWith [] [] = pass
eachOpensWith (opening :: openings) (message :: messages) =
  if startsWith opening message then
    eachOpensWith openings messages
  else
    fail "the message \{debug message} does not open with \{debug opening}"
eachOpensWith openings messages =
  fail
    "the messages \{debug messages} are not one for each of \{debug openings}"

test "walkFilesLenient finds what walkFiles finds in a tree with nothing wrong" = withScratchDir
  (dir => match mkdirAll (joinPath dir "sub/deep")
    Err e => fail "setup failed: \{e}"
    Ok _ => match writeFile (joinPath dir "sub/deep/c.txt") "c"
      Err e => fail "setup failed: \{e}"
      Ok _ => match writeFile (joinPath dir "z.txt") "z"
        Err e => fail "setup failed: \{e}"
        Ok _ =>
          expectEqual
            (map (files => (files, [])) (walkFiles dir))
            (Ok (walkFilesLenient dir)))

test "walkFilesLenient of a root it cannot read gives no files and one message" = withScratchDir
  (dir =>
    let missing = joinPath dir "absent"
    let plain = joinPath dir "plain"
    match writeFile plain "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        oneMessage "ENOENT: \{missing}: " (walkFilesLenient missing),
        oneMessage "ENOTDIR: \{plain}: " (walkFilesLenient plain),
      ])

-- No file and one message that opens with `opening`. The text after the code
-- and the path is the host's own, so it is not compared.
oneMessage : String -> (List String, List String) -> Expectation
oneMessage opening ([], [message]) =
  if startsWith opening message then
    pass
  else
    fail "the message \{debug message} does not open with \{debug opening}"
oneMessage _ other = fail "expected no file and one message, got \{debug other}"

test "walkFilesLenient of an empty directory finds nothing" =
  withScratchDir (dir => expectEqual ([], []) (walkFilesLenient dir))

test "removeTree removes a tree that holds a directory at mode 0 and is Ok for a path already gone" = withScratchDir
  (dir =>
    let tree = joinPath dir "tree"
    match mkdirAll tree
      Err e => fail "setup failed: \{e}"
      Ok _ => match buildMessyTree tree
        Err e => fail "setup failed: \{e}"
        Ok _ => expectAll [
          expectEqual (Ok ()) (removeTree tree),
          expectFalse (pathEntryExists tree),
          expectEqual (Ok ()) (removeTree tree),
          expectEqual (Ok ()) (removeTree (joinPath dir "never-made")),
        ])

test "removeTree removes a plain file and an empty directory" = withScratchDir
  (dir =>
    let file = joinPath dir "f.txt"
    let empty = joinPath dir "empty"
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
    let file = joinPath dir "keep.txt"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual
          (Err "EINVAL: removeTree: the path is empty")
          (removeTree ""),
        expectEqual
          (Err "EINVAL: removeTree: refusing the root directory")
          (removeTree "/"),
        expectEqual
          (Err "EINVAL: removeTree: refusing the root directory")
          (removeTree "//"),
        expectEqual
          (Err "EINVAL: removeTree: keep.txt is not an absolute path")
          (removeTree "keep.txt"),
        expectEqual "EINVAL" (codeOf (removeTree (dir ++ "/x/../keep.txt"))),
        expectEqual "EINVAL" (codeOf (removeTree (dir ++ "/."))),
        expectEqual (Ok "x") (readFile file),
      ])

test "withTempDir gives the function a new directory and removes it afterwards" =
  let seen = Ref ""
  let outcome = withTempDir "medaka-fs-test-" (dir =>
    seen := dir
    (
      startsWith "medaka-fs-test-" (basename dir),
      isDir dir,
      writeFile (joinPath dir "f.txt") "x",
      readFile (joinPath dir "f.txt"),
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
    expectEqual (Err "EINVAL") (mapErr errCode outcome),
    expectFalse !ran,
  ]

test "isSymlink is Ok False for a file and a directory and an Err for a missing path" = withScratchDir
  (dir =>
    let file = joinPath dir "f.txt"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual (Ok False) (isSymlink file),
        expectEqual (Ok False) (isSymlink dir),
        expectEqual "ENOENT" (codeOf (isSymlink (joinPath dir "absent"))),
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
    let file = joinPath dir "f.txt"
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
    let file = joinPath dir "f.txt"
    match writeFile file "x"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual "EINVAL" (codeOf (setFileMode file 4096)),
        expectEqual "EINVAL" (codeOf (setFileMode file (-1))),
        expectEqual
          "ENOENT"
          (codeOf (setFileMode (joinPath dir "absent") 0o600)),
        expectEqual "EINVAL" (codeOf (setFileMode (file ++ "\0") 0o600)),
      ])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false) (mem "mkdirAll" false) (mem "removeTree" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "joinPath" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "expectTrue" false) (mem "fail" false) (mem "pass" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "codeOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "codeOf" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "codeOf" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "buildMessyTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildMessyTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "mkdirAll") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "sub"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "mkdirAll") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "sub/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked/c.txt")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "setFileMode") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked")))) (ELit (LInt 0))))))))))))))))))))))))
(DTypeSig false "lockedNotes" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lockedNotes" ((PVar "root")) (EBlock (DoLet false false (PVar "locked") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked")))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "locked")) (arm (PCon "Err" PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "EACCES: ")) (EApp (EVar "$core.display") (EVar "locked"))) (ELit (LString ": "))))) (arm (PCon "Ok" PWild) () (EListLit))))))
(DTypeSig false "lockedFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lockedFiles" ((PVar "root")) (EMatch (EApp (EVar "lockedNotes") (EVar "root")) (arm (PList) () (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked/c.txt"))))) (arm PWild () (EListLit))))
(DTest false "walkFilesLenient lists files in walkFiles order and reports a directory it cannot read" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildMessyTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PTuple (PVar "files") (PVar "messages")) (EApp (EVar "walkFilesLenient") (EVar "dir"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.txt")))) (EApp (EVar "lockedFiles") (EVar "dir"))) (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sub/b.txt")))))) (EVar "files")) (EApp (EApp (EVar "eachOpensWith") (EApp (EVar "lockedNotes") (EVar "dir"))) (EVar "messages")))))))))))
(DTypeSig false "eachOpensWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expectation"))))
(DFunDef false "eachOpensWith" ((PList) (PList)) (EVar "pass"))
(DFunDef false "eachOpensWith" ((PCons (PVar "opening") (PVar "openings")) (PCons (PVar "message") (PVar "messages"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "opening")) (EVar "message")) (EApp (EApp (EVar "eachOpensWith") (EVar "openings")) (EVar "messages")) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the message ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "message")))) (ELit (LString " does not open with "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "opening")))) (ELit (LString ""))))))
(DFunDef false "eachOpensWith" ((PVar "openings") (PVar "messages")) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the messages ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "messages")))) (ELit (LString " are not one for each of "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "openings")))) (ELit (LString "")))))
(DTest false "walkFilesLenient finds what walkFiles finds in a tree with nothing wrong" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "mkdirAll") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sub/deep")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sub/deep/c.txt")))) (ELit (LString "c"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "z.txt")))) (ELit (LString "z"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "files")) (ETuple (EVar "files") (EListLit)))) (EApp (EVar "walkFiles") (EVar "dir")))) (EApp (EVar "Ok") (EApp (EVar "walkFilesLenient") (EVar "dir")))))))))))))
(DTest false "walkFilesLenient of a root it cannot read gives no files and one message" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "absent")))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "plain")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "plain")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "oneMessage") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString ": ")))) (EApp (EVar "walkFilesLenient") (EVar "missing"))) (EApp (EApp (EVar "oneMessage") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EVar "plain"))) (ELit (LString ": ")))) (EApp (EVar "walkFilesLenient") (EVar "plain"))))))))))))
(DTypeSig false "oneMessage" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Expectation"))))
(DFunDef false "oneMessage" ((PVar "opening") (PTuple (PList) (PList (PVar "message")))) (EIf (EApp (EApp (EVar "startsWith") (EVar "opening")) (EVar "message")) (EVar "pass") (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the message ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "message")))) (ELit (LString " does not open with "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "opening")))) (ELit (LString ""))))))
(DFunDef false "oneMessage" (PWild (PVar "other")) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected no file and one message, got ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))
(DTest false "walkFilesLenient of an empty directory finds nothing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (EApp (EVar "walkFilesLenient") (EVar "dir"))))))
(DTest false "removeTree removes a tree that holds a directory at mode 0 and is Ok for a path already gone" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "tree") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "tree")))) (DoExpr (EMatch (EApp (EVar "mkdirAll") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "buildMessyTree") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "never-made"))))))))))))))))
(DTest false "removeTree removes a plain file and an empty directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "empty") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "empty")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "makeDir") (EVar "empty")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "empty"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "dir"))))))))))))))
(DTest false "removeTree refuses an empty, a root, a relative and a dotted path and removes nothing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "keep.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: the path is empty")))) (EApp (EVar "removeTree") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: refusing the root directory")))) (EApp (EVar "removeTree") (ELit (LString "/")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: refusing the root directory")))) (EApp (EVar "removeTree") (ELit (LString "//")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: keep.txt is not an absolute path")))) (EApp (EVar "removeTree") (ELit (LString "keep.txt")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "removeTree") (EBinOp "++" (EVar "dir") (ELit (LString "/x/../keep.txt")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "removeTree") (EBinOp "++" (EVar "dir") (ELit (LString "/.")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "x")))) (EApp (EVar "readFile") (EVar "file"))))))))))))
(DTest false "withTempDir gives the function a new directory and removes it afterwards" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoExpr (ETuple (EApp (EApp (EVar "startsWith") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "basename") (EVar "dir"))) (EApp (EVar "isDir") (EVar "dir")) (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (ELit (LString "x"))) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EApp (EVar "Ok") (EVar "True")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Ok") (ELit (LString "x")))))) (EVar "outcome")) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir removes the directory when the function returns an Err of its own" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoLet false false (PVar "result") (EAnnot (EApp (EVar "Err") (ELit (LString "mine"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))) (DoExpr (EVar "result")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Err") (ELit (LString "mine"))))) (EVar "outcome")) (EApp (EApp (EVar "expectNotEqual") (ELit (LString ""))) (EUnOp "!" (EVar "seen"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir removes what the function left in the directory, a directory at mode 0 included" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoExpr (EApp (EVar "buildMessyTree") (EVar "dir"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (ELit LUnit)))) (EVar "outcome")) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir with a prefix holding a slash is an Err and runs nothing" (EBlock (DoLet false false (PVar "ran") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "a/b"))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ran")) (EVar "True"))) (DoExpr (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL")))) (EApp (EApp (EVar "mapErr") (EVar "errCode")) (EVar "outcome"))) (EApp (EVar "expectFalse") (EUnOp "!" (EVar "ran"))))))))
(DTest false "isSymlink is Ok False for a file and a directory and an Err for a missing path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "absent")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (EBinOp "++" (EVar "file") (ELit (LString "\0")))))))))))))))
(DTest false "makeTempDir makes a new private directory under the prefix each time" (EMatch (ETuple (EApp (EVar "makeTempDir") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "makeTempDir") (ELit (LString "medaka-fs-test-")))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "first"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "basename") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 448)))) (EApp (EVar "fileMode") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "second")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "makeTempDir failed"))))))
(DTest false "makeTempDir refuses a prefix with a slash or a NUL" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "a/b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "/"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "a\0b"))))))))
(DTest false "setFileMode sets the permission bits of a file and of a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 416)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 416)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 493)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 2541)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 2541)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "dir")) (ELit (LInt 488)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 488)))) (EApp (EVar "fileMode") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "dir")) (ELit (LInt 448)))))))))))))
(DTest false "setFileMode refuses a mode outside 0 to 4095 and a path that is not there" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 4096))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EVar "file")) (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "absent")))) (ELit (LInt 384))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EBinOp "++" (EVar "file") (ELit (LString "\0")))) (ELit (LInt 384))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "errCode" false) (mem "isDir" false) (mem "mkdirAll" false) (mem "removeTree" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "joinPath" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "expectTrue" false) (mem "fail" false) (mem "pass" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "codeOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "codeOf" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "codeOf" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "buildMessyTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildMessyTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "mkdirAll") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "sub"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "mkdirAll") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "sub/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked/c.txt")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "setFileMode") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked")))) (ELit (LInt 0))))))))))))))))))))))))
(DTypeSig false "lockedNotes" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lockedNotes" ((PVar "root")) (EBlock (DoLet false false (PVar "locked") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked")))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "locked")) (arm (PCon "Err" PWild) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "EACCES: ")) (EApp (EVar "$core.display") (EVar "locked"))) (ELit (LString ": "))))) (arm (PCon "Ok" PWild) () (EListLit))))))
(DTypeSig false "lockedFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lockedFiles" ((PVar "root")) (EMatch (EApp (EVar "lockedNotes") (EVar "root")) (arm (PList) () (EListLit (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "locked/c.txt"))))) (arm PWild () (EListLit))))
(DTest false "walkFilesLenient lists files in walkFiles order and reports a directory it cannot read" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildMessyTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PTuple (PVar "files") (PVar "messages")) (EApp (EVar "walkFilesLenient") (EVar "dir"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.txt")))) (EApp (EVar "lockedFiles") (EVar "dir"))) (EListLit (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sub/b.txt")))))) (EVar "files")) (EApp (EApp (EVar "eachOpensWith") (EApp (EVar "lockedNotes") (EVar "dir"))) (EVar "messages")))))))))))
(DTypeSig false "eachOpensWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Expectation"))))
(DFunDef false "eachOpensWith" ((PList) (PList)) (EVar "pass"))
(DFunDef false "eachOpensWith" ((PCons (PVar "opening") (PVar "openings")) (PCons (PVar "message") (PVar "messages"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "opening")) (EVar "message")) (EApp (EApp (EVar "eachOpensWith") (EVar "openings")) (EVar "messages")) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the message ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "message")))) (ELit (LString " does not open with "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "opening")))) (ELit (LString ""))))))
(DFunDef false "eachOpensWith" ((PVar "openings") (PVar "messages")) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the messages ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "messages")))) (ELit (LString " are not one for each of "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "openings")))) (ELit (LString "")))))
(DTest false "walkFilesLenient finds what walkFiles finds in a tree with nothing wrong" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "mkdirAll") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sub/deep")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "sub/deep/c.txt")))) (ELit (LString "c"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "z.txt")))) (ELit (LString "z"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "files")) (ETuple (EVar "files") (EListLit)))) (EApp (EVar "walkFiles") (EVar "dir")))) (EApp (EVar "Ok") (EApp (EVar "walkFilesLenient") (EVar "dir")))))))))))))
(DTest false "walkFilesLenient of a root it cannot read gives no files and one message" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "absent")))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "plain")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "plain")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "oneMessage") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString ": ")))) (EApp (EVar "walkFilesLenient") (EVar "missing"))) (EApp (EApp (EVar "oneMessage") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EVar "plain"))) (ELit (LString ": ")))) (EApp (EVar "walkFilesLenient") (EVar "plain"))))))))))))
(DTypeSig false "oneMessage" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Expectation"))))
(DFunDef false "oneMessage" ((PVar "opening") (PTuple (PList) (PList (PVar "message")))) (EIf (EApp (EApp (EVar "startsWith") (EVar "opening")) (EVar "message")) (EVar "pass") (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the message ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "message")))) (ELit (LString " does not open with "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "opening")))) (ELit (LString ""))))))
(DFunDef false "oneMessage" (PWild (PVar "other")) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected no file and one message, got ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))
(DTest false "walkFilesLenient of an empty directory finds nothing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (EApp (EVar "walkFilesLenient") (EVar "dir"))))))
(DTest false "removeTree removes a tree that holds a directory at mode 0 and is Ok for a path already gone" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "tree") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "tree")))) (DoExpr (EMatch (EApp (EVar "mkdirAll") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "buildMessyTree") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "never-made"))))))))))))))))
(DTest false "removeTree removes a plain file and an empty directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (DoLet false false (PVar "empty") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "empty")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "makeDir") (EMethodRef "empty")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EMethodRef "empty"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "dir"))))))))))))))
(DTest false "removeTree refuses an empty, a root, a relative and a dotted path and removes nothing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "keep.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: the path is empty")))) (EApp (EVar "removeTree") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: refusing the root directory")))) (EApp (EVar "removeTree") (ELit (LString "/")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: refusing the root directory")))) (EApp (EVar "removeTree") (ELit (LString "//")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL: removeTree: keep.txt is not an absolute path")))) (EApp (EVar "removeTree") (ELit (LString "keep.txt")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "removeTree") (EBinOp "++" (EVar "dir") (ELit (LString "/x/../keep.txt")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "removeTree") (EBinOp "++" (EVar "dir") (ELit (LString "/.")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "x")))) (EApp (EVar "readFile") (EVar "file"))))))))))))
(DTest false "withTempDir gives the function a new directory and removes it afterwards" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoExpr (ETuple (EApp (EApp (EVar "startsWith") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "basename") (EVar "dir"))) (EApp (EVar "isDir") (EVar "dir")) (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (ELit (LString "x"))) (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EVar "True") (EApp (EVar "Ok") (EVar "True")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Ok") (ELit (LString "x")))))) (EVar "outcome")) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir removes the directory when the function returns an Err of its own" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoLet false false (PVar "result") (EAnnot (EApp (EVar "Err") (ELit (LString "mine"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))) (DoExpr (EVar "result")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Err") (ELit (LString "mine"))))) (EVar "outcome")) (EApp (EApp (EVar "expectNotEqual") (ELit (LString ""))) (EUnOp "!" (EVar "seen"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir removes what the function left in the directory, a directory at mode 0 included" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EVar "dir"))) (DoExpr (EApp (EVar "buildMessyTree") (EVar "dir"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (ELit LUnit)))) (EVar "outcome")) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EUnOp "!" (EVar "seen")))))))))
(DTest false "withTempDir with a prefix holding a slash is an Err and runs nothing" (EBlock (DoLet false false (PVar "ran") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "a/b"))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "ran")) (EVar "True"))) (DoExpr (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "EINVAL")))) (EApp (EApp (EVar "mapErr") (EVar "errCode")) (EVar "outcome"))) (EApp (EVar "expectFalse") (EUnOp "!" (EVar "ran"))))))))
(DTest false "isSymlink is Ok False for a file and a directory and an Err for a missing path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "absent")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "isSymlink") (EBinOp "++" (EVar "file") (ELit (LString "\0")))))))))))))))
(DTest false "makeTempDir makes a new private directory under the prefix each time" (EMatch (ETuple (EApp (EVar "makeTempDir") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "makeTempDir") (ELit (LString "medaka-fs-test-")))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "first"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "medaka-fs-test-"))) (EApp (EVar "basename") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 448)))) (EApp (EVar "fileMode") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "second")))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "makeTempDir failed"))))))
(DTest false "makeTempDir refuses a prefix with a slash or a NUL" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "a/b"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "/"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "makeTempDir") (ELit (LString "a\0b"))))))))
(DTest false "setFileMode sets the permission bits of a file and of a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 416)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 416)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 493)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 2541)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 2541)))) (EApp (EVar "fileMode") (EVar "file"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "dir")) (ELit (LInt 488)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 488)))) (EApp (EVar "fileMode") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "setFileMode") (EVar "dir")) (ELit (LInt 448)))))))))))))
(DTest false "setFileMode refuses a mode outside 0 to 4095 and a path that is not there" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "f.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EVar "file")) (ELit (LInt 4096))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EVar "file")) (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "absent")))) (ELit (LInt 384))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "setFileMode") (EBinOp "++" (EVar "file") (ELit (LString "\0")))) (ELit (LInt 384))))))))))))))
