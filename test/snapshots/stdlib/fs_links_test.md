# META
source_lines=187
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/fs.mdk` on trees that hold symbolic links.
--
-- A link is made with `makeSymlink`, which is `createSymlink`, so no process
-- starts and this file runs on every engine. The tests of the link externs
-- themselves are in `stdlib/fs_times_test.mdk`; those that need no link are in
-- `stdlib/fs_test.mdk`.

import fs.{
  FileKind(..), entryKind, isDir, makeDirAll, removeTree, walkFiles,
  walkFilesLenient, walkFilesLenientSkipping, withTempDir
}
import io_error.{Kind(..)}
import path.{join}
import test.{expectAll, expectEqual, expectFalse, fail, pass}
import test_process.{makeSymlink, withScratchDir}

-- `a.txt` and `nested/b.txt`, and links:
-- `dangling` to nothing, `tofile` to `a.txt`, `loop` to the root itself and
-- `nested/up` to the root again, as `..`.
buildLinkTree : String -> <FileRead, FileWrite, FileLink> Result String Unit
buildLinkTree root = do
  () <- mapErr display (makeDirAll (join root "nested"))
  () <- writeFile (join root "a.txt") "a"
  () <- writeFile (join root "nested/b.txt") "b"
  () <- makeSymlink "nowhere" (join root "dangling")
  () <- makeSymlink "a.txt" (join root "tofile")
  () <- makeSymlink root (join root "loop")
  makeSymlink ".." (join root "nested/up")

test "walkFilesLenient lists a link to a file, reports a dangling link and does not enter a link to a directory" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ => match walkFilesLenient dir
      (files, [problem]) => expectAll
        [
          expectEqual
            [
              join dir "a.txt",
              join dir "nested/b.txt",
              join dir "tofile",
            ]
            files,
          -- The message is the host's own, so it is not compared.
          expectEqual
            (NotFound, Some (join dir "dangling"))
            (problem.kind, problem.subject),
        ]
      other => fail "expected one error, got \{debug other}")

test "walkFilesLenientSkipping leaves out a skipped directory and still reports a dangling link" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ => match walkFilesLenientSkipping (== join dir "nested") dir
      (files, [problem]) => expectAll [
        expectEqual [join dir "a.txt", join dir "tofile"] files,
        expectEqual
          (NotFound, Some (join dir "dangling"))
          (problem.kind, problem.subject),
      ]
      other => fail "expected one error, got \{debug other}")

test "walkFiles gives up on the tree that walkFilesLenient walks" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ => match walkFiles dir
      Ok _ => fail "walkFiles walked a tree with a dangling link"
      Err _ => pass)

test "isSymlink is True for a link, a dangling link and a link to a directory, and False for what they point at" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ => expectAll [
      expectEqual (Ok True) (isSymlink (join dir "tofile")),
      expectEqual (Ok True) (isSymlink (join dir "dangling")),
      expectEqual (Ok True) (isSymlink (join dir "loop")),
      expectEqual (Ok True) (isSymlink (join dir "nested/up")),
      expectEqual (Ok False) (isSymlink (join dir "a.txt")),
      expectEqual (Ok False) (isSymlink (join dir "nested")),
      expectEqual (Ok False) (isSymlink dir),
    ])

test "removeTree removes the tree and leaves what its links point at" = withScratchDir
  (outside => withScratchDir (dir =>
    let tree = join dir "tree"
    let keep = join outside "keep.txt"
    match makeDirAll tree
      Err e => fail "setup failed: \{e}"
      Ok _ => match buildLinkTree tree
        Err e => fail "setup failed: \{e}"
        Ok _ => match writeFile keep "kept"
          Err e => fail "setup failed: \{e}"
          Ok _ => match makeSymlink outside (join tree "to-outside")
            Err e => fail "setup failed: \{e}"
            Ok _ => match makeSymlink keep (join tree "nested/to-keep")
              Err e => fail "setup failed: \{e}"
              Ok _ => expectAll [
                expectEqual (Ok ()) (removeTree tree),
                expectFalse (pathEntryExists tree),
                expectEqual (Ok "kept") (readFile keep),
                expectEqual (Ok True) (isDir outside),
                expectEqual (Ok ()) (removeTree tree),
              ]))

test "removeTree of a link removes the link and not its target" = withScratchDir
  (dir =>
    let target = join dir "target"
    let link = join dir "link"
    match makeDirAll target
      Err e => fail "setup failed: \{e}"
      Ok _ => match writeFile (join target "f.txt") "x"
        Err e => fail "setup failed: \{e}"
        Ok _ => match makeSymlink target link
          Err e => fail "setup failed: \{e}"
          Ok _ => expectAll [
            expectEqual (Ok ()) (removeTree link),
            expectFalse (pathEntryExists link),
            expectEqual (Ok "x") (readFile (join target "f.txt")),
          ])

test "removeTree of a dangling link removes it" = withScratchDir (dir =>
  let link = join dir "dangling"
  match makeSymlink "nowhere" link
    Err e => fail "setup failed: \{e}"
    Ok _ => expectAll [
      expectEqual (Ok ()) (removeTree link),
      expectFalse (pathEntryExists link),
    ])

test "withTempDir removes a link made inside it and not what it points at" = withScratchDir
  (outside =>
    let keep = join outside "keep.txt"
    match writeFile keep "kept"
      Err e => fail "setup failed: \{e}"
      Ok _ =>
        let outcome = withTempDir "medaka-fs-test-" (dir =>
          makeSymlink outside (join dir "to-outside"))
        expectAll [
          expectEqual (Ok (Ok ())) outcome,
          expectEqual (Ok "kept") (readFile keep),
        ])

test "entryKind of a regular file is RegularFile" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ => expectEqual (Ok RegularFile) (entryKind (join dir "a.txt")))

test "entryKind of a directory is Directory" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ => expectAll [
      expectEqual (Ok Directory) (entryKind dir),
      expectEqual (Ok Directory) (entryKind (join dir "nested")),
    ])

test "entryKind of a link to a file is SymbolicLink and not RegularFile" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ => expectEqual (Ok SymbolicLink) (entryKind (join dir "tofile")))

test "entryKind of a link to a directory is SymbolicLink and not Directory" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ => expectAll [
      expectEqual (Ok SymbolicLink) (entryKind (join dir "loop")),
      expectEqual (Ok SymbolicLink) (entryKind (join dir "nested/up")),
    ])

test "entryKind of a dangling link is SymbolicLink" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ => expectEqual (Ok SymbolicLink) (entryKind (join dir "dangling")))

test "entryKind of a missing path is a NotFound Err with the primitives' code" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ =>
      expectEqual
        (Err (NotFound, "ENOENT"))
        (mapErr (e => (e.kind, e.code)) (entryKind (join dir "absent"))))

test "entryKind of a path below a regular file is an Err" = withScratchDir
  (dir => match buildLinkTree dir
    Err e => fail "setup failed: \{e}"
    Ok _ =>
      expectEqual
        (Err NotADirectory)
        (mapErr (e => e.kind) (entryKind (join dir "a.txt/below"))))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "FileKind" true) (mem "entryKind" false) (mem "isDir" false) (mem "makeDirAll" false) (mem "removeTree" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "walkFilesLenientSkipping" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("io_error") ((mem "Kind" true))))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "fail" false) (mem "pass" false))))
(DUse false (UseGroup ("test_process") ((mem "makeSymlink" false) (mem "withScratchDir" false))))
(DTypeSig false "buildLinkTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite" "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildLinkTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "nested")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "nested/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "makeSymlink") (ELit (LString "nowhere"))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "makeSymlink") (ELit (LString "a.txt"))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tofile"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "makeSymlink") (EVar "root")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "loop"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "makeSymlink") (ELit (LString ".."))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "nested/up")))))))))))))))))))))))))))))
(DTest false "walkFilesLenient lists a link to a file, reports a dangling link and does not enter a link to a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "walkFilesLenient") (EVar "dir")) (arm (PTuple (PVar "files") (PList (PVar "problem"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested/b.txt"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile"))))) (EVar "files")) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "NotFound") (EApp (EVar "Some") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))))) (ETuple (EFieldAccess (EVar "problem") "kind") (EFieldAccess (EVar "problem") "subject")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected one error, got ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "walkFilesLenientSkipping leaves out a skipped directory and still reports a dangling link" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "walkFilesLenientSkipping") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested")))))) (EVar "dir")) (arm (PTuple (PVar "files") (PList (PVar "problem"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile"))))) (EVar "files")) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "NotFound") (EApp (EVar "Some") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))))) (ETuple (EFieldAccess (EVar "problem") "kind") (EFieldAccess (EVar "problem") "subject")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected one error, got ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "walkFiles gives up on the tree that walkFilesLenient walks" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "walkFiles") (EVar "dir")) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "walkFiles walked a tree with a dangling link")))) (arm (PCon "Err" PWild) () (EVar "pass"))))))))
(DTest false "isSymlink is True for a link, a dangling link and a link to a directory, and False for what they point at" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "loop"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested/up"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "dir"))))))))))
(DTest false "removeTree removes the tree and leaves what its links point at" (EApp (EVar "withScratchDir") (ELam ((PVar "outside")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "tree") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoLet false false (PVar "keep") (EApp (EApp (EVar "join") (EVar "outside")) (ELit (LString "keep.txt")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "buildLinkTree") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "keep")) (ELit (LString "kept"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "makeSymlink") (EVar "outside")) (EApp (EApp (EVar "join") (EVar "tree")) (ELit (LString "to-outside")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "makeSymlink") (EVar "keep")) (EApp (EApp (EVar "join") (EVar "tree")) (ELit (LString "nested/to-keep")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "kept")))) (EApp (EVar "readFile") (EVar "keep"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isDir") (EVar "outside"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))))))))))))))))))))))
(DTest false "removeTree of a link removes the link and not its target" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "link")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "target")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "target")) (ELit (LString "f.txt")))) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "makeSymlink") (EVar "target")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "x")))) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "target")) (ELit (LString "f.txt"))))))))))))))))))
(DTest false "removeTree of a dangling link removes it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))) (DoExpr (EMatch (EApp (EApp (EVar "makeSymlink") (ELit (LString "nowhere"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "link"))))))))))))
(DTest false "withTempDir removes a link made inside it and not what it points at" (EApp (EVar "withScratchDir") (ELam ((PVar "outside")) (EBlock (DoLet false false (PVar "keep") (EApp (EApp (EVar "join") (EVar "outside")) (ELit (LString "keep.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "keep")) (ELit (LString "kept"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EApp (EApp (EVar "makeSymlink") (EVar "outside")) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "to-outside"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (ELit LUnit)))) (EVar "outcome")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "kept")))) (EApp (EVar "readFile") (EVar "keep"))))))))))))))
(DTest false "entryKind of a regular file is RegularFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "RegularFile"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt"))))))))))
(DTest false "entryKind of a directory is Directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "Directory"))) (EApp (EVar "entryKind") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "Directory"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested"))))))))))))
(DTest false "entryKind of a link to a file is SymbolicLink and not RegularFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SymbolicLink"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile"))))))))))
(DTest false "entryKind of a link to a directory is SymbolicLink and not Directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SymbolicLink"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "loop"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SymbolicLink"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested/up"))))))))))))
(DTest false "entryKind of a dangling link is SymbolicLink" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SymbolicLink"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling"))))))))))
(DTest false "entryKind of a missing path is a NotFound Err with the primitives' code" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ETuple (EVar "NotFound") (ELit (LString "ENOENT"))))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "code")))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))))))))))
(DTest false "entryKind of a path below a regular file is an Err" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotADirectory"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt/below")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "FileKind" true) (mem "entryKind" false) (mem "isDir" false) (mem "makeDirAll" false) (mem "removeTree" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "walkFilesLenientSkipping" false) (mem "withTempDir" false))))
(DUse false (UseGroup ("io_error") ((mem "Kind" true))))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "fail" false) (mem "pass" false))))
(DUse false (UseGroup ("test_process") ((mem "makeSymlink" false) (mem "withScratchDir" false))))
(DTypeSig false "buildLinkTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite" "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildLinkTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "nested")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "nested/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "makeSymlink") (ELit (LString "nowhere"))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "makeSymlink") (ELit (LString "a.txt"))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tofile"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "makeSymlink") (EVar "root")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "loop"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "makeSymlink") (ELit (LString ".."))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "nested/up")))))))))))))))))))))))))))))
(DTest false "walkFilesLenient lists a link to a file, reports a dangling link and does not enter a link to a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "walkFilesLenient") (EVar "dir")) (arm (PTuple (PVar "files") (PList (PVar "problem"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested/b.txt"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile"))))) (EVar "files")) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "NotFound") (EApp (EVar "Some") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))))) (ETuple (EFieldAccess (EVar "problem") "kind") (EFieldAccess (EVar "problem") "subject")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected one error, got ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "walkFilesLenientSkipping leaves out a skipped directory and still reports a dangling link" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "walkFilesLenientSkipping") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested")))))) (EVar "dir")) (arm (PTuple (PVar "files") (PList (PVar "problem"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile"))))) (EVar "files")) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "NotFound") (EApp (EVar "Some") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))))) (ETuple (EFieldAccess (EVar "problem") "kind") (EFieldAccess (EVar "problem") "subject")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected one error, got ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "walkFiles gives up on the tree that walkFilesLenient walks" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "walkFiles") (EVar "dir")) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "walkFiles walked a tree with a dangling link")))) (arm (PCon "Err" PWild) () (EVar "pass"))))))))
(DTest false "isSymlink is True for a link, a dangling link and a link to a directory, and False for what they point at" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "loop"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested/up"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "dir"))))))))))
(DTest false "removeTree removes the tree and leaves what its links point at" (EApp (EVar "withScratchDir") (ELam ((PVar "outside")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "tree") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoLet false false (PVar "keep") (EApp (EApp (EVar "join") (EVar "outside")) (ELit (LString "keep.txt")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "buildLinkTree") (EVar "tree")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EVar "keep")) (ELit (LString "kept"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "makeSymlink") (EVar "outside")) (EApp (EApp (EVar "join") (EVar "tree")) (ELit (LString "to-outside")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "makeSymlink") (EVar "keep")) (EApp (EApp (EVar "join") (EVar "tree")) (ELit (LString "nested/to-keep")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "tree"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "kept")))) (EApp (EVar "readFile") (EVar "keep"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isDir") (EVar "outside"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "tree"))))))))))))))))))))))
(DTest false "removeTree of a link removes the link and not its target" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "link")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "target")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "target")) (ELit (LString "f.txt")))) (ELit (LString "x"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "makeSymlink") (EVar "target")) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "x")))) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "target")) (ELit (LString "f.txt"))))))))))))))))))
(DTest false "removeTree of a dangling link removes it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))) (DoExpr (EMatch (EApp (EApp (EVar "makeSymlink") (ELit (LString "nowhere"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "removeTree") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "link"))))))))))))
(DTest false "withTempDir removes a link made inside it and not what it points at" (EApp (EVar "withScratchDir") (ELam ((PVar "outside")) (EBlock (DoLet false false (PVar "keep") (EApp (EApp (EVar "join") (EVar "outside")) (ELit (LString "keep.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "keep")) (ELit (LString "kept"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "outcome") (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-fs-test-"))) (ELam ((PVar "dir")) (EApp (EApp (EVar "makeSymlink") (EVar "outside")) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "to-outside"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (ELit LUnit)))) (EVar "outcome")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "kept")))) (EApp (EVar "readFile") (EVar "keep"))))))))))))))
(DTest false "entryKind of a regular file is RegularFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "RegularFile"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt"))))))))))
(DTest false "entryKind of a directory is Directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "Directory"))) (EApp (EVar "entryKind") (EVar "dir"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "Directory"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested"))))))))))))
(DTest false "entryKind of a link to a file is SymbolicLink and not RegularFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SymbolicLink"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile"))))))))))
(DTest false "entryKind of a link to a directory is SymbolicLink and not Directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SymbolicLink"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "loop"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SymbolicLink"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nested/up"))))))))))))
(DTest false "entryKind of a dangling link is SymbolicLink" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SymbolicLink"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling"))))))))))
(DTest false "entryKind of a missing path is a NotFound Err with the primitives' code" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ETuple (EVar "NotFound") (ELit (LString "ENOENT"))))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "code")))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))))))))))
(DTest false "entryKind of a path below a regular file is an Err" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildLinkTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotADirectory"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "entryKind") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.txt/below")))))))))))
