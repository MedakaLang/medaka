# META
source_lines=148
stages=DESUGAR,MARK
# SOURCE
import fs as FS
import io.{ownerOnlyMode}
import path.{dirname, joinPath}
import temp as T
import test.{
  Expectation, expectAll, expectEqual, expectErr, expectFalse, expectNotEqual,
  fail
}
import test_process.{withScratchDir}

permissionBits : Int
permissionBits = 511

ownerDirectoryPermissions : Int
ownerDirectoryPermissions = 448

privateFileChecks : String -> <IO> Expectation
privateFileChecks scratch =
  let dir = joinPath scratch "parent with spaces"
  match makeDir dir
    Err e => fail e
    Ok _ => match (T.createFileIn dir, T.createFileIn dir)
      (Ok first, Ok second) => expectAll [
        expectEqual dir (dirname first),
        expectEqual dir (dirname second),
        expectNotEqual first second,
        expectEqual (Ok True) (FS.isFile first),
        expectEqual (Ok True) (FS.isFile second),
        expectEqual
          (Ok 0)
          (map
            (mode => bitAnd mode (permissionBits - ownerOnlyMode))
            (fileMode first)),
        expectEqual
          (Ok 0)
          (map
            (mode => bitAnd mode (permissionBits - ownerOnlyMode))
            (fileMode second)),
        expectEqual (Ok [||]) (readFileBytes first),
        expectEqual (Ok [||]) (readFileBytes second),
      ]
      (Err e, _) => fail e
      (_, Err e) => fail e

privateDirChecks : String -> <IO> Expectation
privateDirChecks scratch =
  let dir = joinPath scratch "parent with spaces"
  match makeDir dir
    Err e => fail e
    Ok _ => match (T.createDirIn dir, T.createDirIn dir)
      (Ok first, Ok second) => expectAll [
        expectEqual dir (dirname first),
        expectEqual dir (dirname second),
        expectNotEqual first second,
        expectEqual (Ok True) (FS.isDir first),
        expectEqual (Ok True) (FS.isDir second),
        expectEqual
          (Ok 0)
          (map
            (mode => bitAnd mode (permissionBits - ownerDirectoryPermissions))
            (fileMode first)),
        expectEqual
          (Ok 0)
          (map
            (mode => bitAnd mode (permissionBits - ownerDirectoryPermissions))
            (fileMode second)),
        expectEqual (Ok []) (listDir first),
        expectEqual (Ok []) (listDir second),
      ]
      (Err e, _) => fail e
      (_, Err e) => fail e

invalidParentChecks : String -> <IO> Expectation
invalidParentChecks scratch =
  let absent = joinPath scratch "absent"
  let regular = joinPath scratch "regular"
  match writeFile regular "intact"
    Err e => fail e
    Ok _ => expectAll [
      expectErr (T.createFileIn absent),
      expectErr (T.createDirIn absent),
      expectErr (T.createFileIn regular),
      expectErr (T.createDirIn regular),
      expectEqual (Ok "intact") (readFile regular),
    ]

scopedSuccessChecks : String -> <IO> Expectation
scopedSuccessChecks dir =
  let captured = Ref ""
  let result = T.withFileIn dir (path =>
    captured := path
    do
      () <- writeFile path "hello"
      readFile path)
  expectAll [
    expectEqual (Ok "hello") result,
    expectEqual dir (dirname !captured),
    expectFalse (fileExists !captured),
  ]

scopedFailureChecks : String -> <IO> Expectation
scopedFailureChecks dir =
  let captured = Ref ""
  let result = T.withFileIn dir (path =>
    captured := path
    Err "callback failure" : Result String Unit)
  expectAll [
    expectEqual (Err "callback failure") result,
    expectFalse (fileExists !captured),
  ]

cleanupFailureChecks : String -> <IO> Expectation
cleanupFailureChecks dir =
  let success = T.withFileIn dir (path => do
    () <- removeFile path
    Ok "callback success")
  let failure = T.withFileIn dir (path => do
    () <- removeFile path
    Err "callback failure" : Result String Unit)
  expectAll [
    expectErr success,
    expectEqual (Err "callback failure") failure,
  ]

test "temporary files are private, empty, unique, and in the requested directory" =
  withScratchDir privateFileChecks

test "temporary directories are private, empty, unique, and in the requested directory" =
  withScratchDir privateDirChecks

test "creation reports invalid parents and preserves existing files" =
  withScratchDir invalidParentChecks

test "scoped file returns the callback result and removes the file" =
  withScratchDir scopedSuccessChecks

test "scoped file removes the file when the callback fails" =
  withScratchDir scopedFailureChecks

test "scoped cleanup reports failure while preserving a callback error" =
  withScratchDir cleanupFailureChecks

test "a relative parent produces a relative path" = match T.createFileIn "."
  Err e => fail e
  Ok path =>
    let parent = dirname path
    let removed = removeFile path
    expectAll [expectEqual "." parent, expectEqual (Ok ()) removed]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("fs") "FS"))
(DUse false (UseGroup ("io") ((mem "ownerOnlyMode" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false) (mem "joinPath" false))))
(DUse false (UseAlias ("temp") "T"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectErr" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "permissionBits" (TyCon "Int"))
(DFunDef false "permissionBits" () (ELit (LInt 511)))
(DTypeSig false "ownerDirectoryPermissions" (TyCon "Int"))
(DFunDef false "ownerDirectoryPermissions" () (ELit (LInt 448)))
(DTypeSig false "privateFileChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "privateFileChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EVar "scratch")) (ELit (LString "parent with spaces")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "T.createFileIn") (EVar "dir")) (EApp (EVar "T.createFileIn") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "second"))) (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isFile") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isFile") (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerOnlyMode"))))) (EApp (EVar "fileMode") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerOnlyMode"))))) (EApp (EVar "fileMode") (EVar "second")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "readFileBytes") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "readFileBytes") (EVar "second")))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EVar "e"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EVar "e")))))))))
(DTypeSig false "privateDirChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "privateDirChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EVar "scratch")) (ELit (LString "parent with spaces")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "T.createDirIn") (EVar "dir")) (EApp (EVar "T.createDirIn") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "second"))) (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isDir") (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerDirectoryPermissions"))))) (EApp (EVar "fileMode") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerDirectoryPermissions"))))) (EApp (EVar "fileMode") (EVar "second")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "second")))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EVar "e"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EVar "e")))))))))
(DTypeSig false "invalidParentChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "invalidParentChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "absent") (EApp (EApp (EVar "joinPath") (EVar "scratch")) (ELit (LString "absent")))) (DoLet false false (PVar "regular") (EApp (EApp (EVar "joinPath") (EVar "scratch")) (ELit (LString "regular")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "regular")) (ELit (LString "intact"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectErr") (EApp (EVar "T.createFileIn") (EVar "absent"))) (EApp (EVar "expectErr") (EApp (EVar "T.createDirIn") (EVar "absent"))) (EApp (EVar "expectErr") (EApp (EVar "T.createFileIn") (EVar "regular"))) (EApp (EVar "expectErr") (EApp (EVar "T.createDirIn") (EVar "regular"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "intact")))) (EApp (EVar "readFile") (EVar "regular"))))))))))
(DTypeSig false "scopedSuccessChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "scopedSuccessChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "captured") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "captured")) (EVar "path"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "hello")))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EVar "readFile") (EVar "path"))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "hello")))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EUnOp "!" (EVar "captured")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EUnOp "!" (EVar "captured")))))))))
(DTypeSig false "scopedFailureChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "scopedFailureChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "captured") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "captured")) (EVar "path"))) (DoExpr (EAnnot (EApp (EVar "Err") (ELit (LString "callback failure"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "callback failure")))) (EVar "result")) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EUnOp "!" (EVar "captured")))))))))
(DTypeSig false "cleanupFailureChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "cleanupFailureChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "success") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeFile") (EVar "path"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit (LString "callback success")))))))))) (DoLet false false (PVar "failure") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeFile") (EVar "path"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EAnnot (EApp (EVar "Err") (ELit (LString "callback failure"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectErr") (EVar "success")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "callback failure")))) (EVar "failure")))))))
(DTest false "temporary files are private, empty, unique, and in the requested directory" (EApp (EVar "withScratchDir") (EVar "privateFileChecks")))
(DTest false "temporary directories are private, empty, unique, and in the requested directory" (EApp (EVar "withScratchDir") (EVar "privateDirChecks")))
(DTest false "creation reports invalid parents and preserves existing files" (EApp (EVar "withScratchDir") (EVar "invalidParentChecks")))
(DTest false "scoped file returns the callback result and removes the file" (EApp (EVar "withScratchDir") (EVar "scopedSuccessChecks")))
(DTest false "scoped file removes the file when the callback fails" (EApp (EVar "withScratchDir") (EVar "scopedFailureChecks")))
(DTest false "scoped cleanup reports failure while preserving a callback error" (EApp (EVar "withScratchDir") (EVar "cleanupFailureChecks")))
(DTest false "a relative parent produces a relative path" (EMatch (EApp (EVar "T.createFileIn") (ELit (LString "."))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" (PVar "path")) () (EBlock (DoLet false false (PVar "parent") (EApp (EVar "dirname") (EVar "path"))) (DoLet false false (PVar "removed") (EApp (EVar "removeFile") (EVar "path"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "."))) (EVar "parent")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "removed")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("fs") "FS"))
(DUse false (UseGroup ("io") ((mem "ownerOnlyMode" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false) (mem "joinPath" false))))
(DUse false (UseAlias ("temp") "T"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectErr" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "permissionBits" (TyCon "Int"))
(DFunDef false "permissionBits" () (ELit (LInt 511)))
(DTypeSig false "ownerDirectoryPermissions" (TyCon "Int"))
(DFunDef false "ownerDirectoryPermissions" () (ELit (LInt 448)))
(DTypeSig false "privateFileChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "privateFileChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EVar "scratch")) (ELit (LString "parent with spaces")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "T.createFileIn") (EVar "dir")) (EApp (EVar "T.createFileIn") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "second"))) (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isFile") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isFile") (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerOnlyMode"))))) (EApp (EVar "fileMode") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerOnlyMode"))))) (EApp (EVar "fileMode") (EVar "second")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "readFileBytes") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "readFileBytes") (EVar "second")))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EVar "e"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EVar "e")))))))))
(DTypeSig false "privateDirChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "privateDirChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "joinPath") (EVar "scratch")) (ELit (LString "parent with spaces")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "T.createDirIn") (EVar "dir")) (EApp (EVar "T.createDirIn") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "second"))) (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isDir") (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerDirectoryPermissions"))))) (EApp (EVar "fileMode") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerDirectoryPermissions"))))) (EApp (EVar "fileMode") (EVar "second")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "second")))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EVar "e"))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EVar "e")))))))))
(DTypeSig false "invalidParentChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "invalidParentChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "absent") (EApp (EApp (EVar "joinPath") (EVar "scratch")) (ELit (LString "absent")))) (DoLet false false (PVar "regular") (EApp (EApp (EVar "joinPath") (EVar "scratch")) (ELit (LString "regular")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "regular")) (ELit (LString "intact"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectErr") (EApp (EVar "T.createFileIn") (EVar "absent"))) (EApp (EVar "expectErr") (EApp (EVar "T.createDirIn") (EVar "absent"))) (EApp (EVar "expectErr") (EApp (EVar "T.createFileIn") (EVar "regular"))) (EApp (EVar "expectErr") (EApp (EVar "T.createDirIn") (EVar "regular"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "intact")))) (EApp (EVar "readFile") (EVar "regular"))))))))))
(DTypeSig false "scopedSuccessChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "scopedSuccessChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "captured") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "captured")) (EVar "path"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "hello")))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EVar "readFile") (EVar "path"))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "hello")))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EUnOp "!" (EVar "captured")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EUnOp "!" (EVar "captured")))))))))
(DTypeSig false "scopedFailureChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "scopedFailureChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "captured") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "captured")) (EVar "path"))) (DoExpr (EAnnot (EApp (EVar "Err") (ELit (LString "callback failure"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "callback failure")))) (EVar "result")) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EUnOp "!" (EVar "captured")))))))))
(DTypeSig false "cleanupFailureChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "cleanupFailureChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "success") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeFile") (EVar "path"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit (LString "callback success")))))))))) (DoLet false false (PVar "failure") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeFile") (EVar "path"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EAnnot (EApp (EVar "Err") (ELit (LString "callback failure"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectErr") (EVar "success")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "callback failure")))) (EVar "failure")))))))
(DTest false "temporary files are private, empty, unique, and in the requested directory" (EApp (EVar "withScratchDir") (EVar "privateFileChecks")))
(DTest false "temporary directories are private, empty, unique, and in the requested directory" (EApp (EVar "withScratchDir") (EVar "privateDirChecks")))
(DTest false "creation reports invalid parents and preserves existing files" (EApp (EVar "withScratchDir") (EVar "invalidParentChecks")))
(DTest false "scoped file returns the callback result and removes the file" (EApp (EVar "withScratchDir") (EVar "scopedSuccessChecks")))
(DTest false "scoped file removes the file when the callback fails" (EApp (EVar "withScratchDir") (EVar "scopedFailureChecks")))
(DTest false "scoped cleanup reports failure while preserving a callback error" (EApp (EVar "withScratchDir") (EVar "cleanupFailureChecks")))
(DTest false "a relative parent produces a relative path" (EMatch (EApp (EVar "T.createFileIn") (ELit (LString "."))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" (PVar "path")) () (EBlock (DoLet false false (PVar "parent") (EApp (EVar "dirname") (EVar "path"))) (DoLet false false (PVar "removed") (EApp (EVar "removeFile") (EVar "path"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "."))) (EVar "parent")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "removed")))))))))
