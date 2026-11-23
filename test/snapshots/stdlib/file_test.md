# META
source_lines=200
stages=DESUGAR,MARK
# SOURCE
import bytes as B
import array as A
import file as F
import path.{joinPath}
import test.{Expectation, expectAll, expectEqual, fail}
import test_process.{withScratchDir}

readerChecks : String -> <FileRead, FileWrite> Expectation
readerChecks dir =
  let path = joinPath dir "reader.bin"
  match writeFileBytes path [|0, 1, 2, 3, 254, 255|]
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let first = map B.toArray (F.read reader 1)
        let second = map B.toArray (F.read reader 3)
        let seek = F.seekReader reader 1
        let afterSeek = map B.toArray (F.read reader 20)
        let eof = map B.toArray (F.read reader 1)
        let negative = F.read reader (-1)
        let badSeek = F.seekReader reader (-1)
        let closed = F.closeReader reader
        let afterClose = F.read reader 1
        expectAll [
          expectEqual (Ok [|0|]) first,
          expectEqual (Ok [|1, 2, 3|]) second,
          expectEqual (Ok ()) seek,
          expectEqual (Ok [|1, 2, 3, 254, 255|]) afterSeek,
          expectEqual (Ok [||]) eof,
          expectEqual
            (Some F.InvalidInput)
            (map (e => e.kind) (getError negative)),
          expectEqual
            (Some F.InvalidInput)
            (map (e => e.kind) (getError badSeek)),
          expectEqual (Ok ()) closed,
          expectEqual (Some F.Closed) (map (e => e.kind) (getError afterClose)),
        ]

getError : Result e a -> Option e
getError (Err e) = Some e
getError (Ok _) = None

writerChecks : String -> <FileRead, FileWrite> Expectation
writerChecks dir =
  let path = joinPath dir "writer.bin"
  let written = F.withWriter path (writer => do
    () <- F.write writer (B.fromArrayAssumeByteDomain [|0, 1, 2, 3|])
    () <- F.write writer (B.fromArrayAssumeByteDomain [|254, 255|])
    () <- F.seekWriter writer 1
    F.write writer (B.fromArrayAssumeByteDomain [|10, 11|]))
  expectAll [
    expectEqual (Ok ()) written,
    expectEqual (Ok [|0, 10, 11, 3, 254, 255|]) (readFileBytes path),
  ]

missingChecks : String -> <FileRead> Expectation
missingChecks dir =
  let path = joinPath dir "missing"
  expectEqual
    (Some F.NotFound)
    (map (e => e.kind) (getError (F.openReader path)))

boundaryChecks : String -> <FileRead, FileWrite> Expectation
boundaryChecks dir =
  let path = joinPath dir "boundary.bin"
  let payload = A.makeWith 8205 (i => i % 256)
  match writeFileBytes path payload
    Err e => fail e
    Ok _ =>
      let actual = F.withReader path (reader => do
        first <- F.read reader 8190
        second <- F.read reader 20
        third <- F.read reader 20
        Ok (B.toArray first, B.toArray second, B.toArray third))
      expectEqual
        (Ok (
          A.sliceClamped 0 8190 payload,
          A.sliceClamped 8190 8192 payload,
          A.sliceClamped 8192 8205 payload,
        ))
        actual

writerBoundaryChecks : String -> <FileRead, FileWrite> Expectation
writerBoundaryChecks dir =
  let path = joinPath dir "writer-boundary.bin"
  let payload = A.makeWith 150000 (i => i % 256)
  let bytes = B.fromArrayAssumeByteDomain payload
  let written = F.withWriter path (writer => do
    () <- F.write writer (B.take 5000 bytes)
    F.write writer (B.drop 5000 bytes))
  expectAll [
    expectEqual (Ok ()) written,
    expectEqual (Ok payload) (readFileBytes path),
  ]

handleChecks : String -> <FileRead, FileWrite> Expectation
handleChecks dir =
  let path = joinPath dir "handles.bin"
  match writeFileBytes path [|5, 6|]
    Err e => fail e
    Ok _ => match (F.openReader path, F.openReader path, F.openReader path)
      (Ok first, Ok middle, Ok last) =>
        let firstByte = map B.toArray (F.read first 1)
        let middleClosed = F.closeReader middle
        let reopened = F.openReader path
        let stale = F.read middle 1
        let lastByte = map B.toArray (F.read last 1)
        let (reopenByte, reopenClosed) = match reopened
          Err e => (Err e, Err e)
          Ok fresh =>
            let result = map B.toArray (F.read fresh 1)
            (result, F.closeReader fresh)
        let firstClosed = F.closeReader first
        let lastClosed = F.closeReader last
        expectAll [
          expectEqual (Ok [|5|]) firstByte,
          expectEqual (Ok ()) middleClosed,
          expectEqual (Some F.Closed) (map (e => e.kind) (getError stale)),
          expectEqual (Ok [|5|]) lastByte,
          expectEqual (Ok [|5|]) reopenByte,
          expectEqual (Ok ()) reopenClosed,
          expectEqual (Ok ()) firstClosed,
          expectEqual (Ok ()) lastClosed,
        ]
      _ => fail "could not open the independent readers"

readManyOpen : (path : String) -> Int -> <FileRead path> Result F.FileError Int
readManyOpen _ 0 = Ok 0
readManyOpen path count = F.withReader path (reader => do
  nested <- readManyOpen path (count - 1)
  bytes <- F.read reader 1
  Ok (nested + B.length bytes))

manyHandlesCheck : String -> <FileRead, FileWrite> Expectation
manyHandlesCheck dir =
  let path = joinPath dir "many-handles.bin"
  match writeFileBytes path [|42|]
    Err e => fail e
    Ok _ => expectEqual (Ok 128) (readManyOpen path 128)

readerCleanupCheck : String -> <FileRead, FileWrite> Expectation
readerCleanupCheck dir =
  let path = joinPath dir "reader-cleanup.bin"
  match writeFileBytes path [|42|]
    Err e => fail e
    Ok _ =>
      let saved = Ref None
      let expected = F.FileError { kind = F.InvalidInput, message = "callback" }
      let result = F.withReader path (reader => do
        let _ = saved := Some reader
        Err expected : Result F.FileError Unit)
      let after = do
        reader <- !saved
        map (e => e.kind) (getError (F.read reader 1))
      expectAll [
        expectEqual (Err expected) result,
        expectEqual (Some F.Closed) after,
      ]

writerCleanupCheck : String -> <FileRead, FileWrite> Expectation
writerCleanupCheck dir =
  let path = joinPath dir "writer-cleanup.bin"
  let saved = Ref None
  let expected = F.FileError { kind = F.InvalidInput, message = "callback" }
  let result = F.withWriter path (writer => do
    let _ = saved := Some writer
    () <- F.write writer (B.fromArrayAssumeByteDomain [|42|])
    Err expected : Result F.FileError Unit)
  let after = do
    writer <- !saved
    map
      (e => e.kind)
      (getError (F.write writer (B.fromArrayAssumeByteDomain [|1|])))
  expectAll [
    expectEqual (Err expected) result,
    expectEqual (Some F.Closed) after,
    expectEqual (Ok [|42|]) (readFileBytes path),
  ]

test "buffered reads, seeking, and closed readers" =
  withScratchDir (dir => expectAll [readerChecks dir, readerCleanupCheck dir])

test "buffered writes flush on seek and close" =
  withScratchDir (dir => expectAll [writerChecks dir, writerCleanupCheck dir])

test "opening a missing file reports its kind" = withScratchDir missingChecks

test "reading crosses the internal buffer boundary" =
  withScratchDir boundaryChecks

test "writes larger than the buffer retain every byte" =
  withScratchDir writerBoundaryChecks

test "closing and reopening preserves independent stream identities" =
  withScratchDir handleChecks

test "many streams remain usable after registry growth" =
  withScratchDir manyHandlesCheck
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("file") "F"))
(DUse false (UseGroup ("path") ((mem "joinPath" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "readerChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "readerChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "reader.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "second") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 3))))) (DoLet false false (PVar "seek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (ELit (LInt 1)))) (DoLet false false (PVar "afterSeek") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20))))) (DoLet false false (PVar "eof") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "negative") (EApp (EApp (EVar "F.read") (EVar "reader")) (EUnOp "-" (ELit (LInt 1))))) (DoLet false false (PVar "badSeek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (EUnOp "-" (ELit (LInt 1))))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoLet false false (PVar "afterClose") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 0))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "seek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255))))) (EVar "afterSeek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "negative")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "badSeek")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "afterClose")))))))))))))))
(DTypeSig false "getError" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "e"))))
(DFunDef false "getError" ((PCon "Err" (PVar "e"))) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "getError" ((PCon "Ok" PWild)) (EVar "None"))
(DTypeSig false "writerChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer.bin")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 254)) (ELit (LInt 255)))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.seekWriter") (EVar "writer")) (ELit (LInt 1)))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 10)) (ELit (LInt 11)))))))))))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 0)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "missingChecks" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Expectation"))))
(DFunDef false "missingChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "missing")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.NotFound"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EVar "F.openReader") (EVar "path"))))))))
(DTypeSig false "boundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "boundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "boundary.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 8205))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "actual") (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 8190)))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20)))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20)))) (ELam ((PVar "third")) (EApp (EVar "Ok") (ETuple (EApp (EVar "B.toArray") (EVar "first")) (EApp (EVar "B.toArray") (EVar "second")) (EApp (EVar "B.toArray") (EVar "third"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 0))) (ELit (LInt 8190))) (EVar "payload")) (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 8190))) (ELit (LInt 8192))) (EVar "payload")) (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 8192))) (ELit (LInt 8205))) (EVar "payload"))))) (EVar "actual")))))))))
(DTypeSig false "writerBoundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerBoundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer-boundary.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 150000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "bytes") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "payload"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EApp (EVar "B.take") (ELit (LInt 5000))) (EVar "bytes")))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EApp (EVar "B.drop") (ELit (LInt 5000))) (EVar "bytes")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "payload"))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "handleChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "handleChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "handles.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 5)) (ELit (LInt 6)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "F.openReader") (EVar "path")) (EApp (EVar "F.openReader") (EVar "path")) (EApp (EVar "F.openReader") (EVar "path"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "middle")) (PCon "Ok" (PVar "last"))) () (EBlock (DoLet false false (PVar "firstByte") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "first")) (ELit (LInt 1))))) (DoLet false false (PVar "middleClosed") (EApp (EVar "F.closeReader") (EVar "middle"))) (DoLet false false (PVar "reopened") (EApp (EVar "F.openReader") (EVar "path"))) (DoLet false false (PVar "stale") (EApp (EApp (EVar "F.read") (EVar "middle")) (ELit (LInt 1)))) (DoLet false false (PVar "lastByte") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "last")) (ELit (LInt 1))))) (DoLet false false (PTuple (PVar "reopenByte") (PVar "reopenClosed")) (EMatch (EVar "reopened") (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EVar "Err") (EVar "e")) (EApp (EVar "Err") (EVar "e")))) (arm (PCon "Ok" (PVar "fresh")) () (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "fresh")) (ELit (LInt 1))))) (DoExpr (ETuple (EVar "result") (EApp (EVar "F.closeReader") (EVar "fresh")))))))) (DoLet false false (PVar "firstClosed") (EApp (EVar "F.closeReader") (EVar "first"))) (DoLet false false (PVar "lastClosed") (EApp (EVar "F.closeReader") (EVar "last"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "firstByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "middleClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "stale")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "lastByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "reopenByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "reopenClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "firstClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "lastClosed"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "could not open the independent readers"))))))))))
(DTypeSig false "readManyOpen" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Int"))))))
(DFunDef false "readManyOpen" (PWild (PLit (LInt 0))) (EApp (EVar "Ok") (ELit (LInt 0))))
(DFunDef false "readManyOpen" ((PVar "path") (PVar "count")) (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readManyOpen") (EVar "path")) (EBinOp "-" (EVar "count") (ELit (LInt 1))))) (ELam ((PVar "nested")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EBinOp "+" (EVar "nested") (EApp (EVar "B.length") (EVar "bytes")))))))))))
(DTypeSig false "manyHandlesCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "manyHandlesCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "many-handles.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 42)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EApp (EVar "readManyOpen") (EVar "path")) (ELit (LInt 128)))))))))
(DTypeSig false "readerCleanupCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "readerCleanupCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "reader-cleanup.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 42)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "saved") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "message" (ELit (LString "callback")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (ELet false PWild (EApp (EApp (EVar "setRef") (EVar "saved")) (EApp (EVar "Some") (EVar "reader"))) (EAnnot (EApp (EVar "Err") (EVar "expected")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))) (DoLet false false (PVar "after") (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "saved"))) (ELam ((PVar "reader")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EVar "after")))))))))))
(DTypeSig false "writerCleanupCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerCleanupCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer-cleanup.bin")))) (DoLet false false (PVar "saved") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "message" (ELit (LString "callback")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (ELet false PWild (EApp (EApp (EVar "setRef") (EVar "saved")) (EApp (EVar "Some") (EVar "writer"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 42)))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EAnnot (EApp (EVar "Err") (EVar "expected")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))))))) (DoLet false false (PVar "after") (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "saved"))) (ELam ((PVar "writer")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 1)))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EVar "after")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 42))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTest false "buffered reads, seeking, and closed readers" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "readerChecks") (EVar "dir")) (EApp (EVar "readerCleanupCheck") (EVar "dir")))))))
(DTest false "buffered writes flush on seek and close" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "writerChecks") (EVar "dir")) (EApp (EVar "writerCleanupCheck") (EVar "dir")))))))
(DTest false "opening a missing file reports its kind" (EApp (EVar "withScratchDir") (EVar "missingChecks")))
(DTest false "reading crosses the internal buffer boundary" (EApp (EVar "withScratchDir") (EVar "boundaryChecks")))
(DTest false "writes larger than the buffer retain every byte" (EApp (EVar "withScratchDir") (EVar "writerBoundaryChecks")))
(DTest false "closing and reopening preserves independent stream identities" (EApp (EVar "withScratchDir") (EVar "handleChecks")))
(DTest false "many streams remain usable after registry growth" (EApp (EVar "withScratchDir") (EVar "manyHandlesCheck")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("file") "F"))
(DUse false (UseGroup ("path") ((mem "joinPath" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "readerChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "readerChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "reader.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "second") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 3))))) (DoLet false false (PVar "seek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (ELit (LInt 1)))) (DoLet false false (PVar "afterSeek") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20))))) (DoLet false false (PVar "eof") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "negative") (EApp (EApp (EVar "F.read") (EVar "reader")) (EUnOp "-" (ELit (LInt 1))))) (DoLet false false (PVar "badSeek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (EUnOp "-" (ELit (LInt 1))))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoLet false false (PVar "afterClose") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 0))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "seek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255))))) (EVar "afterSeek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "negative")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "badSeek")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "afterClose")))))))))))))))
(DTypeSig false "getError" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "e"))))
(DFunDef false "getError" ((PCon "Err" (PVar "e"))) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "getError" ((PCon "Ok" PWild)) (EVar "None"))
(DTypeSig false "writerChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer.bin")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 254)) (ELit (LInt 255)))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.seekWriter") (EVar "writer")) (ELit (LInt 1)))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 10)) (ELit (LInt 11)))))))))))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 0)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "missingChecks" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Expectation"))))
(DFunDef false "missingChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "missing")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.NotFound"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EVar "F.openReader") (EVar "path"))))))))
(DTypeSig false "boundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "boundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "boundary.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 8205))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "actual") (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 8190)))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20)))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20)))) (ELam ((PVar "third")) (EApp (EVar "Ok") (ETuple (EApp (EVar "B.toArray") (EVar "first")) (EApp (EVar "B.toArray") (EVar "second")) (EApp (EVar "B.toArray") (EVar "third"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 0))) (ELit (LInt 8190))) (EVar "payload")) (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 8190))) (ELit (LInt 8192))) (EVar "payload")) (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 8192))) (ELit (LInt 8205))) (EVar "payload"))))) (EVar "actual")))))))))
(DTypeSig false "writerBoundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerBoundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer-boundary.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 150000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "bytes") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "payload"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EApp (EVar "B.take") (ELit (LInt 5000))) (EVar "bytes")))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EApp (EVar "B.drop") (ELit (LInt 5000))) (EVar "bytes")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "payload"))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "handleChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "handleChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "handles.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 5)) (ELit (LInt 6)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "F.openReader") (EVar "path")) (EApp (EVar "F.openReader") (EVar "path")) (EApp (EVar "F.openReader") (EVar "path"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "middle")) (PCon "Ok" (PVar "last"))) () (EBlock (DoLet false false (PVar "firstByte") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "first")) (ELit (LInt 1))))) (DoLet false false (PVar "middleClosed") (EApp (EVar "F.closeReader") (EVar "middle"))) (DoLet false false (PVar "reopened") (EApp (EVar "F.openReader") (EVar "path"))) (DoLet false false (PVar "stale") (EApp (EApp (EVar "F.read") (EVar "middle")) (ELit (LInt 1)))) (DoLet false false (PVar "lastByte") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "last")) (ELit (LInt 1))))) (DoLet false false (PTuple (PVar "reopenByte") (PVar "reopenClosed")) (EMatch (EVar "reopened") (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EVar "Err") (EVar "e")) (EApp (EVar "Err") (EVar "e")))) (arm (PCon "Ok" (PVar "fresh")) () (EBlock (DoLet false false (PVar "result") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "fresh")) (ELit (LInt 1))))) (DoExpr (ETuple (EVar "result") (EApp (EVar "F.closeReader") (EVar "fresh")))))))) (DoLet false false (PVar "firstClosed") (EApp (EVar "F.closeReader") (EVar "first"))) (DoLet false false (PVar "lastClosed") (EApp (EVar "F.closeReader") (EVar "last"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "firstByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "middleClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "stale")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "lastByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "reopenByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "reopenClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "firstClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "lastClosed"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "could not open the independent readers"))))))))))
(DTypeSig false "readManyOpen" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Int"))))))
(DFunDef false "readManyOpen" (PWild (PLit (LInt 0))) (EApp (EVar "Ok") (ELit (LInt 0))))
(DFunDef false "readManyOpen" ((PVar "path") (PVar "count")) (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readManyOpen") (EVar "path")) (EBinOp "-" (EDictApp "count") (ELit (LInt 1))))) (ELam ((PVar "nested")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EBinOp "+" (EVar "nested") (EApp (EVar "B.length") (EVar "bytes")))))))))))
(DTypeSig false "manyHandlesCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "manyHandlesCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "many-handles.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 42)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EApp (EVar "readManyOpen") (EVar "path")) (ELit (LInt 128)))))))))
(DTypeSig false "readerCleanupCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "readerCleanupCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "reader-cleanup.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 42)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "saved") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "message" (ELit (LString "callback")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (ELet false PWild (EApp (EApp (EVar "setRef") (EVar "saved")) (EApp (EVar "Some") (EVar "reader"))) (EAnnot (EApp (EVar "Err") (EVar "expected")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))) (DoLet false false (PVar "after") (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "saved"))) (ELam ((PVar "reader")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EVar "after")))))))))))
(DTypeSig false "writerCleanupCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerCleanupCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer-cleanup.bin")))) (DoLet false false (PVar "saved") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "message" (ELit (LString "callback")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (ELet false PWild (EApp (EApp (EVar "setRef") (EVar "saved")) (EApp (EVar "Some") (EVar "writer"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 42)))))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EAnnot (EApp (EVar "Err") (EVar "expected")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))))))) (DoLet false false (PVar "after") (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "saved"))) (ELam ((PVar "writer")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 1)))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EVar "after")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 42))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTest false "buffered reads, seeking, and closed readers" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "readerChecks") (EVar "dir")) (EApp (EVar "readerCleanupCheck") (EVar "dir")))))))
(DTest false "buffered writes flush on seek and close" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "writerChecks") (EVar "dir")) (EApp (EVar "writerCleanupCheck") (EVar "dir")))))))
(DTest false "opening a missing file reports its kind" (EApp (EVar "withScratchDir") (EVar "missingChecks")))
(DTest false "reading crosses the internal buffer boundary" (EApp (EVar "withScratchDir") (EVar "boundaryChecks")))
(DTest false "writes larger than the buffer retain every byte" (EApp (EVar "withScratchDir") (EVar "writerBoundaryChecks")))
(DTest false "closing and reopening preserves independent stream identities" (EApp (EVar "withScratchDir") (EVar "handleChecks")))
(DTest false "many streams remain usable after registry growth" (EApp (EVar "withScratchDir") (EVar "manyHandlesCheck")))
