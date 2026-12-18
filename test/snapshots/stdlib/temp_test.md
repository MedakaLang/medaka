# META
source_lines=154
stages=DESUGAR,MARK
# SOURCE
import fs as FS
import io.{ownerOnlyMode}
import io_error.{IoError, Kind(..), fromHostTextAt, new}
import path.{dirname, join}
import temp as T
import test.{
  Expectation, expectAll, expectEqual, expectFalse, expectNotEqual, fail
}
import test_process.{withScratchDir}

permissionBits : Int
permissionBits = 511

ownerDirectoryPermissions : Int
ownerDirectoryPermissions = 448

privateFileChecks : String -> <IO> Expectation
privateFileChecks scratch =
  let dir = join scratch "parent with spaces"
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
      (Err e, _) => fail (display e)
      (_, Err e) => fail (display e)

privateDirChecks : String -> <IO> Expectation
privateDirChecks scratch =
  let dir = join scratch "parent with spaces"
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
      (Err e, _) => fail (display e)
      (_, Err e) => fail (display e)

kindOfErr : Result IoError a -> Result Kind a
kindOfErr result = mapErr (e => e.kind) result

invalidParentChecks : String -> <IO> Expectation
invalidParentChecks scratch =
  let absent = join scratch "absent"
  let regular = join scratch "regular"
  match writeFile regular "intact"
    Err e => fail e
    Ok _ => expectAll [
      expectEqual (Err NotFound) (kindOfErr (T.createFileIn absent)),
      expectEqual (Err NotFound) (kindOfErr (T.createDirIn absent)),
      expectEqual (Err NotADirectory) (kindOfErr (T.createFileIn regular)),
      expectEqual (Err NotADirectory) (kindOfErr (T.createDirIn regular)),
      expectEqual (Ok "intact") (readFile regular),
    ]

callbackFailure : IoError
callbackFailure = new Other "callback failure"

scopedSuccessChecks : String -> <IO> Expectation
scopedSuccessChecks dir =
  let captured = Ref ""
  let result = T.withFileIn dir (path =>
    captured := path
    do
      () <- mapErr (fromHostTextAt path) (writeFile path "hello")
      mapErr (fromHostTextAt path) (readFile path))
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
    Err callbackFailure : Result IoError Unit)
  expectAll [
    expectEqual (Err callbackFailure) result,
    expectFalse (fileExists !captured),
  ]

cleanupFailureChecks : String -> <IO> Expectation
cleanupFailureChecks dir =
  let success = T.withFileIn dir (path => do
    () <- mapErr (fromHostTextAt path) (removeFile path)
    Ok "callback success")
  let failure = T.withFileIn dir (path => do
    () <- mapErr (fromHostTextAt path) (removeFile path)
    Err callbackFailure : Result IoError Unit)
  expectAll [
    expectEqual (Err NotFound) (kindOfErr success),
    expectEqual (Err callbackFailure) failure,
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
  Err e => fail (display e)
  Ok path =>
    let parent = dirname path
    let removed = removeFile path
    expectAll [expectEqual "." parent, expectEqual (Ok ()) removed]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("fs") "FS"))
(DUse false (UseGroup ("io") ((mem "ownerOnlyMode" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "fromHostTextAt" false) (mem "new" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false) (mem "join" false))))
(DUse false (UseAlias ("temp") "T"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "permissionBits" (TyCon "Int"))
(DFunDef false "permissionBits" () (ELit (LInt 511)))
(DTypeSig false "ownerDirectoryPermissions" (TyCon "Int"))
(DFunDef false "ownerDirectoryPermissions" () (ELit (LInt 448)))
(DTypeSig false "privateFileChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "privateFileChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "join") (EVar "scratch")) (ELit (LString "parent with spaces")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "T.createFileIn") (EVar "dir")) (EApp (EVar "T.createFileIn") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "second"))) (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isFile") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isFile") (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerOnlyMode"))))) (EApp (EVar "fileMode") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerOnlyMode"))))) (EApp (EVar "fileMode") (EVar "second")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "readFileBytes") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "readFileBytes") (EVar "second")))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EApp (EVar "display") (EVar "e")))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EApp (EVar "display") (EVar "e"))))))))))
(DTypeSig false "privateDirChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "privateDirChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "join") (EVar "scratch")) (ELit (LString "parent with spaces")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "T.createDirIn") (EVar "dir")) (EApp (EVar "T.createDirIn") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "second"))) (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isDir") (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerDirectoryPermissions"))))) (EApp (EVar "fileMode") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerDirectoryPermissions"))))) (EApp (EVar "fileMode") (EVar "second")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "second")))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EApp (EVar "display") (EVar "e")))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EApp (EVar "display") (EVar "e"))))))))))
(DTypeSig false "kindOfErr" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "Kind")) (TyVar "a"))))
(DFunDef false "kindOfErr" ((PVar "result")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EVar "result")))
(DTypeSig false "invalidParentChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "invalidParentChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "absent") (EApp (EApp (EVar "join") (EVar "scratch")) (ELit (LString "absent")))) (DoLet false false (PVar "regular") (EApp (EApp (EVar "join") (EVar "scratch")) (ELit (LString "regular")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "regular")) (ELit (LString "intact"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotFound"))) (EApp (EVar "kindOfErr") (EApp (EVar "T.createFileIn") (EVar "absent")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotFound"))) (EApp (EVar "kindOfErr") (EApp (EVar "T.createDirIn") (EVar "absent")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotADirectory"))) (EApp (EVar "kindOfErr") (EApp (EVar "T.createFileIn") (EVar "regular")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotADirectory"))) (EApp (EVar "kindOfErr") (EApp (EVar "T.createDirIn") (EVar "regular")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "intact")))) (EApp (EVar "readFile") (EVar "regular"))))))))))
(DTypeSig false "callbackFailure" (TyCon "IoError"))
(DFunDef false "callbackFailure" () (EApp (EApp (EVar "new") (EVar "Other")) (ELit (LString "callback failure"))))
(DTypeSig false "scopedSuccessChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "scopedSuccessChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "captured") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "captured")) (EVar "path"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "hello"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "readFile") (EVar "path")))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "hello")))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EUnOp "!" (EVar "captured")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EUnOp "!" (EVar "captured")))))))))
(DTypeSig false "scopedFailureChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "scopedFailureChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "captured") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "captured")) (EVar "path"))) (DoExpr (EAnnot (EApp (EVar "Err") (EVar "callbackFailure")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "callbackFailure"))) (EVar "result")) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EUnOp "!" (EVar "captured")))))))))
(DTypeSig false "cleanupFailureChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "cleanupFailureChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "success") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit (LString "callback success")))))))))) (DoLet false false (PVar "failure") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EAnnot (EApp (EVar "Err") (EVar "callbackFailure")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotFound"))) (EApp (EVar "kindOfErr") (EVar "success"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "callbackFailure"))) (EVar "failure")))))))
(DTest false "temporary files are private, empty, unique, and in the requested directory" (EApp (EVar "withScratchDir") (EVar "privateFileChecks")))
(DTest false "temporary directories are private, empty, unique, and in the requested directory" (EApp (EVar "withScratchDir") (EVar "privateDirChecks")))
(DTest false "creation reports invalid parents and preserves existing files" (EApp (EVar "withScratchDir") (EVar "invalidParentChecks")))
(DTest false "scoped file returns the callback result and removes the file" (EApp (EVar "withScratchDir") (EVar "scopedSuccessChecks")))
(DTest false "scoped file removes the file when the callback fails" (EApp (EVar "withScratchDir") (EVar "scopedFailureChecks")))
(DTest false "scoped cleanup reports failure while preserving a callback error" (EApp (EVar "withScratchDir") (EVar "cleanupFailureChecks")))
(DTest false "a relative parent produces a relative path" (EMatch (EApp (EVar "T.createFileIn") (ELit (LString "."))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "display") (EVar "e")))) (arm (PCon "Ok" (PVar "path")) () (EBlock (DoLet false false (PVar "parent") (EApp (EVar "dirname") (EVar "path"))) (DoLet false false (PVar "removed") (EApp (EVar "removeFile") (EVar "path"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "."))) (EVar "parent")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "removed")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("fs") "FS"))
(DUse false (UseGroup ("io") ((mem "ownerOnlyMode" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "fromHostTextAt" false) (mem "new" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false) (mem "join" false))))
(DUse false (UseAlias ("temp") "T"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "permissionBits" (TyCon "Int"))
(DFunDef false "permissionBits" () (ELit (LInt 511)))
(DTypeSig false "ownerDirectoryPermissions" (TyCon "Int"))
(DFunDef false "ownerDirectoryPermissions" () (ELit (LInt 448)))
(DTypeSig false "privateFileChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "privateFileChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "join") (EVar "scratch")) (ELit (LString "parent with spaces")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "T.createFileIn") (EVar "dir")) (EApp (EVar "T.createFileIn") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "second"))) (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isFile") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isFile") (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerOnlyMode"))))) (EApp (EVar "fileMode") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerOnlyMode"))))) (EApp (EVar "fileMode") (EVar "second")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "readFileBytes") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EVar "readFileBytes") (EVar "second")))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EApp (EMethodRef "display") (EVar "e")))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EApp (EMethodRef "display") (EVar "e"))))))))))
(DTypeSig false "privateDirChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "privateDirChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "join") (EVar "scratch")) (ELit (LString "parent with spaces")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "T.createDirIn") (EVar "dir")) (EApp (EVar "T.createDirIn") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "second"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EVar "second"))) (EApp (EApp (EVar "expectNotEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "FS.isDir") (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerDirectoryPermissions"))))) (EApp (EVar "fileMode") (EVar "first")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mode")) (EApp (EApp (EVar "bitAnd") (EVar "mode")) (EBinOp "-" (EVar "permissionBits") (EVar "ownerDirectoryPermissions"))))) (EApp (EVar "fileMode") (EVar "second")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "listDir") (EVar "second")))))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EApp (EMethodRef "display") (EVar "e")))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EApp (EMethodRef "display") (EVar "e"))))))))))
(DTypeSig false "kindOfErr" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "Kind")) (TyVar "a"))))
(DFunDef false "kindOfErr" ((PVar "result")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EVar "result")))
(DTypeSig false "invalidParentChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "invalidParentChecks" ((PVar "scratch")) (EBlock (DoLet false false (PVar "absent") (EApp (EApp (EVar "join") (EVar "scratch")) (ELit (LString "absent")))) (DoLet false false (PVar "regular") (EApp (EApp (EVar "join") (EVar "scratch")) (ELit (LString "regular")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "regular")) (ELit (LString "intact"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotFound"))) (EApp (EVar "kindOfErr") (EApp (EVar "T.createFileIn") (EVar "absent")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotFound"))) (EApp (EVar "kindOfErr") (EApp (EVar "T.createDirIn") (EVar "absent")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotADirectory"))) (EApp (EVar "kindOfErr") (EApp (EVar "T.createFileIn") (EVar "regular")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotADirectory"))) (EApp (EVar "kindOfErr") (EApp (EVar "T.createDirIn") (EVar "regular")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "intact")))) (EApp (EVar "readFile") (EVar "regular"))))))))))
(DTypeSig false "callbackFailure" (TyCon "IoError"))
(DFunDef false "callbackFailure" () (EApp (EApp (EVar "new") (EVar "Other")) (ELit (LString "callback failure"))))
(DTypeSig false "scopedSuccessChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "scopedSuccessChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "captured") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "captured")) (EVar "path"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "hello"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "readFile") (EVar "path")))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "hello")))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EVar "dir")) (EApp (EVar "dirname") (EUnOp "!" (EVar "captured")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EUnOp "!" (EVar "captured")))))))))
(DTypeSig false "scopedFailureChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "scopedFailureChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "captured") (EApp (EVar "Ref") (ELit (LString "")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "captured")) (EVar "path"))) (DoExpr (EAnnot (EApp (EVar "Err") (EVar "callbackFailure")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "callbackFailure"))) (EVar "result")) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EUnOp "!" (EVar "captured")))))))))
(DTypeSig false "cleanupFailureChecks" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Expectation"))))
(DFunDef false "cleanupFailureChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "success") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit (LString "callback success")))))))))) (DoLet false false (PVar "failure") (EApp (EApp (EVar "T.withFileIn") (EVar "dir")) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EAnnot (EApp (EVar "Err") (EVar "callbackFailure")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "NotFound"))) (EApp (EVar "kindOfErr") (EVar "success"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "callbackFailure"))) (EVar "failure")))))))
(DTest false "temporary files are private, empty, unique, and in the requested directory" (EApp (EVar "withScratchDir") (EVar "privateFileChecks")))
(DTest false "temporary directories are private, empty, unique, and in the requested directory" (EApp (EVar "withScratchDir") (EVar "privateDirChecks")))
(DTest false "creation reports invalid parents and preserves existing files" (EApp (EVar "withScratchDir") (EVar "invalidParentChecks")))
(DTest false "scoped file returns the callback result and removes the file" (EApp (EVar "withScratchDir") (EVar "scopedSuccessChecks")))
(DTest false "scoped file removes the file when the callback fails" (EApp (EVar "withScratchDir") (EVar "scopedFailureChecks")))
(DTest false "scoped cleanup reports failure while preserving a callback error" (EApp (EVar "withScratchDir") (EVar "cleanupFailureChecks")))
(DTest false "a relative parent produces a relative path" (EMatch (EApp (EVar "T.createFileIn") (ELit (LString "."))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "display") (EVar "e")))) (arm (PCon "Ok" (PVar "path")) () (EBlock (DoLet false false (PVar "parent") (EApp (EVar "dirname") (EVar "path"))) (DoLet false false (PVar "removed") (EApp (EVar "removeFile") (EVar "path"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "."))) (EVar "parent")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "removed")))))))))
