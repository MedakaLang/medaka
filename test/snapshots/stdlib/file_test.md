# META
source_lines=652
stages=DESUGAR,MARK
# SOURCE
import bytes as B
import array as A
import file as F
import file.{readBoth, sameBlocks}
import list.{reverse}
import path.{joinPath}
import string.{repeat}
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
  match F.openReader path
    Ok _ => fail "opened a missing file"
    Err e => expectAll [
      expectEqual F.NotFound e.kind,
      expectEqual path e.path,
      expectEqual "\{path}: \{e.message}" (display e),
    ]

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
      let expected =
        F.FileError { kind = F.InvalidInput, path = path, message = "callback" }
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
  let expected =
    F.FileError { kind = F.InvalidInput, path = path, message = "callback" }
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

test "readBytes gives the whole file, past several blocks" = withScratchDir
  (dir =>
    let path = joinPath dir "whole.bin"
    let payload = A.makeWith 200005 (i => i * 7 % 256)
    match writeFileBytes path payload
      Err e => fail e
      Ok () =>
        expectEqual
          (Ok (B.fromArrayAssumeByteDomain payload))
          (F.readBytes path))

test "readBytes of an empty file is the empty bytes" = withScratchDir (dir =>
  let path = joinPath dir "empty.bin"
  match writeFileBytes path [||]
    Err e => fail e
    Ok () => expectEqual (Ok 0) (map B.length (F.readBytes path)))

test "readBytes of a directory or a missing path names it and says why" = withScratchDir
  (dir =>
    let missing = joinPath dir "missing"
    expectEqual
      [Some (F.WrongKind, dir), Some (F.NotFound, missing)]
      [
        map (e => (e.kind, e.path)) (getError (F.readBytes dir)),
        map (e => (e.kind, e.path)) (getError (F.readBytes missing)),
      ])

test "opening a missing file reports its kind and its path" =
  withScratchDir missingChecks

test "reading crosses the internal buffer boundary" =
  withScratchDir boundaryChecks

test "writes larger than the buffer retain every byte" =
  withScratchDir writerBoundaryChecks

test "closing and reopening preserves independent stream identities" =
  withScratchDir handleChecks

test "many streams remain usable after registry growth" =
  withScratchDir manyHandlesCheck

delimiterChecks : String -> <FileRead, FileWrite> Expectation
delimiterChecks dir =
  let path = joinPath dir "delimited.bin"
  match writeFileBytes path [|0, 255, 44, 44, 65, 66, 44, 67|]
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let first = map (map B.toArray) (F.readUntil reader 44)
        let second = map (map B.toArray) (F.readUntil reader 44)
        let raw = map B.toArray (F.read reader 1)
        let third = map (map B.toArray) (F.readUntil reader 44)
        let last = map (map B.toArray) (F.readUntil reader 44)
        let eof = F.readUntil reader 44
        let seek = F.seekReader reader 2
        let reread = map (map B.toArray) (F.readUntil reader 44)
        let closed = F.closeReader reader
        let afterClose = F.readUntil reader 44
        expectAll [
          expectEqual (Ok (Some [|0, 255, 44|])) first,
          expectEqual (Ok (Some [|44|])) second,
          expectEqual (Ok [|65|]) raw,
          expectEqual (Ok (Some [|66, 44|])) third,
          expectEqual (Ok (Some [|67|])) last,
          expectEqual (Ok None) eof,
          expectEqual (Ok ()) seek,
          expectEqual (Ok (Some [|44|])) reread,
          expectEqual (Ok ()) closed,
          expectEqual (Some F.Closed) (map (e => e.kind) (getError afterClose)),
        ]

lineChecks : String -> <FileRead, FileWrite> Expectation
lineChecks dir =
  let path = joinPath dir "lines.txt"
  match writeFileBytes path [|10, 97, 13, 10, 10, 98, 13, 99, 10, 120, 13|]
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let empty = F.readLine reader
        let crlf = F.readLine reader
        let blank = F.readLine reader
        let embeddedCR = F.readLine reader
        let finalCR = F.readLine reader
        let eof = F.readLine reader
        let closed = F.closeReader reader
        let afterClose = F.readLine reader
        expectAll [
          expectEqual (Ok (Some "")) empty,
          expectEqual (Ok (Some "a")) crlf,
          expectEqual (Ok (Some "")) blank,
          expectEqual (Ok (Some "b\rc")) embeddedCR,
          expectEqual (Ok (Some "x\r")) finalCR,
          expectEqual (Ok None) eof,
          expectEqual (Ok ()) closed,
          expectEqual (Some F.Closed) (map (e => e.kind) (getError afterClose)),
        ]

emptyLineChecks : String -> <FileRead, FileWrite> Expectation
emptyLineChecks dir =
  let path = joinPath dir "empty.txt"
  match writeFileBytes path [||]
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let line = F.readLine reader
        let bytes = F.readUntil reader 10
        let closed = F.closeReader reader
        expectAll [
          expectEqual (Ok None) line,
          expectEqual (Ok None) bytes,
          expectEqual (Ok ()) closed,
        ]

invalidLineChecks : String -> <FileRead, FileWrite> Expectation
invalidLineChecks dir =
  let path = joinPath dir "invalid-lines.txt"
  match writeFileBytes path [|0x61, 0xc0, 0xaf, 10, 111, 107, 10, 0xe2, 0x82|]
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let invalid = F.readLine reader
        let next = F.readLine reader
        let truncated = F.readLine reader
        let eof = F.readLine reader
        let closed = F.closeReader reader
        expectAll [
          expectEqual
            (Some F.InvalidInput)
            (map (e => e.kind) (getError invalid)),
          expectEqual (Ok (Some "ok")) next,
          expectEqual
            (Some F.InvalidInput)
            (map (e => e.kind) (getError truncated)),
          expectEqual (Ok None) eof,
          expectEqual (Ok ()) closed,
        ]

recordBoundaryChecks : String -> <FileRead, FileWrite> Expectation
recordBoundaryChecks dir =
  let path = joinPath dir "record-boundary.txt"
  let first = A.makeWith 8191 (_ => 97)
  let payload =
    arrayFromList (toList first ++ [13, 10, 0xf0, 0x9f, 0x90, 0x9f, 10, 122])
  match writeFileBytes path payload
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let longLine = F.readLine reader
        let unicode = F.readLine reader
        let final = F.readLine reader
        let eof = F.readLine reader
        let closed = F.closeReader reader
        expectAll [
          expectEqual (Ok (Some (repeat 8191 "a"))) longLine,
          expectEqual (Ok (Some "🐟")) unicode,
          expectEqual (Ok (Some "z")) final,
          expectEqual (Ok None) eof,
          expectEqual (Ok ()) closed,
        ]

foldObserved : Ref (List String) ->
  F.FileError ->
  Int ->
  String ->
  Result F.FileError Int
foldObserved seen expected acc line =
  seen := line :: !seen
  if line == "c" then Err expected else Ok (acc + 1)

foldLineChecks : String -> <FileRead, FileWrite> Expectation
foldLineChecks dir =
  let path = joinPath dir "fold-lines.txt"
  match writeFileBytes path [|97, 10, 98, 10, 99, 10, 100, 10|]
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let seen = Ref ([] : List String)
        let expected =
          F.FileError { kind = F.InvalidInput, path = path, message = "stop" }
        let folded = F.foldLines reader (foldObserved seen expected) 5
        let visited = reverse !seen
        let next = F.readLine reader
        let eof = F.readLine reader
        let seek = F.seekReader reader 0
        let full = F.foldLines reader (acc line => Ok (acc ++ line)) "initial:"
        let closed = F.closeReader reader
        expectAll [
          expectEqual (Err expected) folded,
          expectEqual ["a", "b", "c"] visited,
          expectEqual (Ok (Some "d")) next,
          expectEqual (Ok None) eof,
          expectEqual (Ok ()) seek,
          expectEqual (Ok "initial:abcd") full,
          expectEqual (Ok ()) closed,
        ]

longRecordChecks : String -> <FileRead, FileWrite> Expectation
longRecordChecks dir =
  let path = joinPath dir "long-record.txt"
  let payload = A.makeWith 150002 (i =>
    if i == 150000 then 10 else if i == 150001 then 120 else 97)
  match writeFileBytes path payload
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let first = F.readLine reader
        let second = F.readLine reader
        let eof = F.readLine reader
        let closed = F.closeReader reader
        expectAll [
          expectEqual (Ok (Some (repeat 150000 "a"))) first,
          expectEqual (Ok (Some "x")) second,
          expectEqual (Ok None) eof,
          expectEqual (Ok ()) closed,
        ]

unicodeBoundaryChecks : String -> <FileRead, FileWrite> Expectation
unicodeBoundaryChecks dir =
  let path = joinPath dir "unicode-boundary.txt"
  let payload = A.makeWith 8197 (i =>
    if i < 8191 then
      97
    else if i == 8191 then
      0xf0
    else if i == 8192 then
      0x9f
    else if i == 8193 then
      0x90
    else if i == 8194 then
      0x9f
    else if i == 8195 then
      10
    else
      120)
  match writeFileBytes path payload
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let first = F.readLine reader
        let next = F.readLine reader
        let closed = F.closeReader reader
        expectAll [
          expectEqual (Ok (Some (repeat 8191 "a" ++ "🐟"))) first,
          expectEqual (Ok (Some "x")) next,
          expectEqual (Ok ()) closed,
        ]

manyLinesChecks : String -> <FileRead, FileWrite> Expectation
manyLinesChecks dir =
  let path = joinPath dir "many-lines.txt"
  let payload = A.makeWith 60000 (i => if isEven i then 120 else 10)
  match writeFileBytes path payload
    Err e => fail e
    Ok _ => match F.openReader path
      Err e => fail (debug e)
      Ok reader =>
        let count = F.foldLines reader (n _ => Ok (n + 1)) 0
        let eof = F.readLine reader
        let closed = F.closeReader reader
        expectAll [
          expectEqual (Ok 30000) count,
          expectEqual (Ok None) eof,
          expectEqual (Ok ()) closed,
        ]

test "delimiter reads retain the delimiter and share the byte cursor" =
  withScratchDir delimiterChecks

test "line reads handle empty lines, CRLF, and unterminated input" =
  withScratchDir lineChecks

test "an empty file returns no line or delimited record" =
  withScratchDir emptyLineChecks

test "invalid UTF-8 consumes its line and permits reading the next" =
  withScratchDir invalidLineChecks

test "line reads cross buffer boundaries without losing UTF-8 or CRLF" =
  withScratchDir recordBoundaryChecks

test "line folds stop at callback errors and leave the next line unread" =
  withScratchDir foldLineChecks

test "a line larger than several buffers is read in full" =
  withScratchDir longRecordChecks

test "a UTF-8 character can straddle the buffer boundary" =
  withScratchDir unicodeBoundaryChecks

test "line folds consume a long file without exhausting the stack" =
  withScratchDir manyLinesChecks

-- # sameContent

-- `n` bytes counting up and wrapping at 256.
ramp : Int -> Array Int
ramp n = A.makeWith n (i => bitAnd i 255)

-- Larger than two of the 64 KiB blocks `sameContent` asks for.
bigBytes : Array Int
bigBytes = ramp 200000

-- `sameBlocks` over two readers whose blocks differ in length: the second
-- reader has had its first 100 bytes read away, so its first block is shorter
-- than the first reader's.
misalignedVerdict : String ->
  String ->
  <FileRead, FileWrite> Result F.FileError (Result F.FileError Bool)
misalignedVerdict a b = F.withReader a (ra => F.withReader b (rb => do
  _ <- F.read rb 100
  Ok (sameBlocks ra rb)))

test "sameBlocks compares readers that return blocks of different lengths" = withScratchDir
  (dir =>
    let a = joinPath dir "a.bin"
    let b = joinPath dir "b.bin"
    let content = ramp 30000
    match writeFileBytes a content
      Err e => fail "setup failed: \{e}"
      Ok _ => match writeFileBytes b (A.concat [|A.make 100 7, content|])
        Err e => fail "setup failed: \{e}"
        Ok _ => expectEqual (Ok (Ok True)) (misalignedVerdict a b))

test "sameBlocks finds a difference after blocks of different lengths" = withScratchDir
  (dir =>
    let a = joinPath dir "a.bin"
    let b = joinPath dir "b.bin"
    let content = ramp 30000
    match writeFileBytes a content
      Err e => fail "setup failed: \{e}"
      Ok _ =>
        match (writeFileBytes
          b
          (A.concat [|A.make 100 7, A.take 29999 content, [|0|]|]))
          Err e => fail "setup failed: \{e}"
          Ok _ => expectEqual (Ok (Ok False)) (misalignedVerdict a b))

test "readBoth of a file and its own prefix is Ok False in both orders" = withScratchDir
  (dir =>
    let a = joinPath dir "a.bin"
    let b = joinPath dir "b.bin"
    match (writeFileBytes a bigBytes, writeFileBytes b (A.take 150000 bigBytes))
      (Ok _, Ok _) => expectAll [
        expectEqual (Ok False) (readBoth a b),
        expectEqual (Ok False) (readBoth b a),
      ]
      other => fail "setup failed: \{debug other}")

appendBytes : (path : String) ->
  Array Int ->
  <FileWrite path> Result F.FileError Unit
appendBytes path xs = F.withAppender path (appender =>
  F.write appender (B.fromArrayAssumeByteDomain xs))

readWithReader : (path : String) ->
  <FileRead path> Result F.FileError (Array Int)
readWithReader path =
  F.withReader path (reader => map B.toArray (F.read reader 100))

appenderCreateChecks : String -> <FileRead, FileWrite> Expectation
appenderCreateChecks dir =
  let path = joinPath dir "appended-new.bin"
  let appended = appendBytes path [|1, 2|]
  expectAll [
    expectEqual (Ok ()) appended,
    expectEqual (Ok [|1, 2|]) (readFileBytes path),
  ]

appenderTwiceChecks : String -> <FileRead, FileWrite> Expectation
appenderTwiceChecks dir =
  let path = joinPath dir "appended-twice.bin"
  let first = appendBytes path [|1, 2|]
  let second = appendBytes path [|3|]
  expectAll [
    expectEqual (Ok ()) first,
    expectEqual (Ok ()) second,
    expectEqual (Ok [|1, 2, 3|]) (readFileBytes path),
  ]

appenderAfterWriterChecks : String -> <FileRead, FileWrite> Expectation
appenderAfterWriterChecks dir =
  let path = joinPath dir "appended-after-writer.bin"
  let written = F.withWriter path (writer =>
    F.write writer (B.fromArrayAssumeByteDomain [|7, 8|]))
  let appended = appendBytes path [|9|]
  expectAll [
    expectEqual (Ok ()) written,
    expectEqual (Ok ()) appended,
    expectEqual (Ok [|7, 8, 9|]) (readFileBytes path),
  ]

appenderBinaryChecks : String -> <FileRead, FileWrite> Expectation
appenderBinaryChecks dir =
  let path = joinPath dir "appended-binary.bin"
  let first = appendBytes path [|255, 254, 0, 128|]
  let second = appendBytes path [|192, 193, 0|]
  let expected = [|255, 254, 0, 128, 192, 193, 0|]
  expectAll [
    expectEqual (Ok ()) first,
    expectEqual (Ok ()) second,
    expectEqual (Ok expected) (readFileBytes path),
    expectEqual (Ok expected) (readWithReader path),
  ]

appenderSeekChecks : String -> <FileRead, FileWrite> Expectation
appenderSeekChecks dir =
  let path = joinPath dir "appended-seek.bin"
  match writeFileBytes path [|1, 2, 3|]
    Err e => fail e
    Ok _ =>
      let appended = F.withAppender path (appender => do
        () <- F.seekWriter appender 0
        F.write appender (B.fromArrayAssumeByteDomain [|4|]))
      expectAll [
        expectEqual (Ok ()) appended,
        expectEqual (Ok [|1, 2, 3, 4|]) (readFileBytes path),
      ]

appenderLargeChecks : String -> <FileRead, FileWrite> Expectation
appenderLargeChecks dir =
  let path = joinPath dir "appended-large.bin"
  let payload = A.makeWith 20000 (i => i % 256)
  let first = appendBytes path [|1|]
  let second = appendBytes path payload
  expectAll [
    expectEqual (Ok ()) first,
    expectEqual (Ok ()) second,
    expectEqual (Ok (A.concat [|[|1|], payload|])) (readFileBytes path),
  ]

test "appending to a missing file creates it" =
  withScratchDir appenderCreateChecks

test "appending twice keeps the first bytes and adds the second" =
  withScratchDir appenderTwiceChecks

test "appending after a writer keeps what the writer wrote" =
  withScratchDir appenderAfterWriterChecks

test "bytes that are not UTF-8 survive appending" =
  withScratchDir appenderBinaryChecks

test "a seek on an appender does not move where its writes land" =
  withScratchDir appenderSeekChecks

test "an append larger than the buffer lands after the existing bytes" =
  withScratchDir appenderLargeChecks
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("file") "F"))
(DUse false (UseGroup ("file") ((mem "readBoth" false) (mem "sameBlocks" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("path") ((mem "joinPath" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "readerChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "readerChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "reader.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "second") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 3))))) (DoLet false false (PVar "seek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (ELit (LInt 1)))) (DoLet false false (PVar "afterSeek") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20))))) (DoLet false false (PVar "eof") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "negative") (EApp (EApp (EVar "F.read") (EVar "reader")) (EUnOp "-" (ELit (LInt 1))))) (DoLet false false (PVar "badSeek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (EUnOp "-" (ELit (LInt 1))))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoLet false false (PVar "afterClose") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 0))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "seek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255))))) (EVar "afterSeek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "negative")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "badSeek")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "afterClose")))))))))))))))
(DTypeSig false "getError" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "e"))))
(DFunDef false "getError" ((PCon "Err" (PVar "e"))) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "getError" ((PCon "Ok" PWild)) (EVar "None"))
(DTypeSig false "writerChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer.bin")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 254)) (ELit (LInt 255)))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.seekWriter") (EVar "writer")) (ELit (LInt 1)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 10)) (ELit (LInt 11)))))))))))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 0)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "missingChecks" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Expectation"))))
(DFunDef false "missingChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "missing")))) (DoExpr (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "opened a missing file")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "F.NotFound")) (EFieldAccess (EVar "e") "kind")) (EApp (EApp (EVar "expectEqual") (EVar "path")) (EFieldAccess (EVar "e") "path")) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "message"))) (ELit (LString "")))) (EApp (EVar "display") (EVar "e"))))))))))
(DTypeSig false "boundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "boundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "boundary.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 8205))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "actual") (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 8190)))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20)))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20)))) (ELam ((PVar "third")) (EApp (EVar "Ok") (ETuple (EApp (EVar "B.toArray") (EVar "first")) (EApp (EVar "B.toArray") (EVar "second")) (EApp (EVar "B.toArray") (EVar "third"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 0))) (ELit (LInt 8190))) (EVar "payload")) (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 8190))) (ELit (LInt 8192))) (EVar "payload")) (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 8192))) (ELit (LInt 8205))) (EVar "payload"))))) (EVar "actual")))))))))
(DTypeSig false "writerBoundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerBoundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer-boundary.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 150000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "bytes") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "payload"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EApp (EVar "B.take") (ELit (LInt 5000))) (EVar "bytes")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EApp (EVar "B.drop") (ELit (LInt 5000))) (EVar "bytes")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "payload"))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "handleChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "handleChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "handles.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 5)) (ELit (LInt 6)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "F.openReader") (EVar "path")) (EApp (EVar "F.openReader") (EVar "path")) (EApp (EVar "F.openReader") (EVar "path"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "middle")) (PCon "Ok" (PVar "last"))) () (EBlock (DoLet false false (PVar "firstByte") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "first")) (ELit (LInt 1))))) (DoLet false false (PVar "middleClosed") (EApp (EVar "F.closeReader") (EVar "middle"))) (DoLet false false (PVar "reopened") (EApp (EVar "F.openReader") (EVar "path"))) (DoLet false false (PVar "stale") (EApp (EApp (EVar "F.read") (EVar "middle")) (ELit (LInt 1)))) (DoLet false false (PVar "lastByte") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "last")) (ELit (LInt 1))))) (DoLet false false (PTuple (PVar "reopenByte") (PVar "reopenClosed")) (EMatch (EVar "reopened") (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EVar "Err") (EVar "e")) (EApp (EVar "Err") (EVar "e")))) (arm (PCon "Ok" (PVar "fresh")) () (EBlock (DoLet false false (PVar "result") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "fresh")) (ELit (LInt 1))))) (DoExpr (ETuple (EVar "result") (EApp (EVar "F.closeReader") (EVar "fresh")))))))) (DoLet false false (PVar "firstClosed") (EApp (EVar "F.closeReader") (EVar "first"))) (DoLet false false (PVar "lastClosed") (EApp (EVar "F.closeReader") (EVar "last"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "firstByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "middleClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "stale")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "lastByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "reopenByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "reopenClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "firstClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "lastClosed"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "could not open the independent readers"))))))))))
(DTypeSig false "readManyOpen" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Int"))))))
(DFunDef false "readManyOpen" (PWild (PLit (LInt 0))) (EApp (EVar "Ok") (ELit (LInt 0))))
(DFunDef false "readManyOpen" ((PVar "path") (PVar "count")) (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readManyOpen") (EVar "path")) (EBinOp "-" (EVar "count") (ELit (LInt 1))))) (ELam ((PVar "nested")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EBinOp "+" (EVar "nested") (EApp (EVar "B.length") (EVar "bytes")))))))))))
(DTypeSig false "manyHandlesCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "manyHandlesCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "many-handles.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 42)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EApp (EVar "readManyOpen") (EVar "path")) (ELit (LInt 128)))))))))
(DTypeSig false "readerCleanupCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "readerCleanupCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "reader-cleanup.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 42)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "saved") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "callback")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "saved")) (EApp (EVar "Some") (EVar "reader"))) (EAnnot (EApp (EVar "Err") (EVar "expected")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))) (DoLet false false (PVar "after") (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "saved"))) (ELam ((PVar "reader")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EVar "after")))))))))))
(DTypeSig false "writerCleanupCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerCleanupCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer-cleanup.bin")))) (DoLet false false (PVar "saved") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "callback")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "saved")) (EApp (EVar "Some") (EVar "writer"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 42)))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EAnnot (EApp (EVar "Err") (EVar "expected")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))))))) (DoLet false false (PVar "after") (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "saved"))) (ELam ((PVar "writer")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 1)))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EVar "after")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 42))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTest false "buffered reads, seeking, and closed readers" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "readerChecks") (EVar "dir")) (EApp (EVar "readerCleanupCheck") (EVar "dir")))))))
(DTest false "buffered writes flush on seek and close" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "writerChecks") (EVar "dir")) (EApp (EVar "writerCleanupCheck") (EVar "dir")))))))
(DTest false "readBytes gives the whole file, past several blocks" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "whole.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 200005))) (ELam ((PVar "i")) (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7))) (ELit (LInt 256)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "payload")))) (EApp (EVar "F.readBytes") (EVar "path"))))))))))
(DTest false "readBytes of an empty file is the empty bytes" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "empty.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (EVar "B.length")) (EApp (EVar "F.readBytes") (EVar "path")))))))))))
(DTest false "readBytes of a directory or a missing path names it and says why" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "missing")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ETuple (EVar "F.WrongKind") (EVar "dir"))) (EApp (EVar "Some") (ETuple (EVar "F.NotFound") (EVar "missing"))))) (EListLit (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "path")))) (EApp (EVar "getError") (EApp (EVar "F.readBytes") (EVar "dir")))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "path")))) (EApp (EVar "getError") (EApp (EVar "F.readBytes") (EVar "missing")))))))))))
(DTest false "opening a missing file reports its kind and its path" (EApp (EVar "withScratchDir") (EVar "missingChecks")))
(DTest false "reading crosses the internal buffer boundary" (EApp (EVar "withScratchDir") (EVar "boundaryChecks")))
(DTest false "writes larger than the buffer retain every byte" (EApp (EVar "withScratchDir") (EVar "writerBoundaryChecks")))
(DTest false "closing and reopening preserves independent stream identities" (EApp (EVar "withScratchDir") (EVar "handleChecks")))
(DTest false "many streams remain usable after registry growth" (EApp (EVar "withScratchDir") (EVar "manyHandlesCheck")))
(DTypeSig false "delimiterChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "delimiterChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "delimited.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 0)) (ELit (LInt 255)) (ELit (LInt 44)) (ELit (LInt 44)) (ELit (LInt 65)) (ELit (LInt 66)) (ELit (LInt 44)) (ELit (LInt 67)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "second") (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "raw") (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "third") (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "last") (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "eof") (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44)))) (DoLet false false (PVar "seek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (ELit (LInt 2)))) (DoLet false false (PVar "reread") (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoLet false false (PVar "afterClose") (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 0)) (ELit (LInt 255)) (ELit (LInt 44)))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 44)))))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 65))))) (EVar "raw")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 66)) (ELit (LInt 44)))))) (EVar "third")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 67)))))) (EVar "last")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "seek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 44)))))) (EVar "reread")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "afterClose")))))))))))))))
(DTypeSig false "lineChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "lineChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "lines.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 10)) (ELit (LInt 97)) (ELit (LInt 13)) (ELit (LInt 10)) (ELit (LInt 10)) (ELit (LInt 98)) (ELit (LInt 13)) (ELit (LInt 99)) (ELit (LInt 10)) (ELit (LInt 120)) (ELit (LInt 13)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "empty") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "crlf") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "blank") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "embeddedCR") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "finalCR") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoLet false false (PVar "afterClose") (EApp (EVar "F.readLine") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString ""))))) (EVar "empty")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "a"))))) (EVar "crlf")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString ""))))) (EVar "blank")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "b\rc"))))) (EVar "embeddedCR")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "x\r"))))) (EVar "finalCR")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "afterClose")))))))))))))))
(DTypeSig false "emptyLineChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "emptyLineChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "empty.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "line") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "bytes") (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 10)))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "line")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "bytes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "invalidLineChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "invalidLineChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "invalid-lines.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 175)) (ELit (LInt 10)) (ELit (LInt 111)) (ELit (LInt 107)) (ELit (LInt 10)) (ELit (LInt 226)) (ELit (LInt 130)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "invalid") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "next") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "truncated") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "invalid")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "ok"))))) (EVar "next")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "truncated")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "recordBoundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "recordBoundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "record-boundary.txt")))) (DoLet false false (PVar "first") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 8191))) (ELam (PWild) (ELit (LInt 97))))) (DoLet false false (PVar "payload") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EVar "toList") (EVar "first")) (EListLit (ELit (LInt 13)) (ELit (LInt 10)) (ELit (LInt 240)) (ELit (LInt 159)) (ELit (LInt 144)) (ELit (LInt 159)) (ELit (LInt 10)) (ELit (LInt 122)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "longLine") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "unicode") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "final") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EApp (EVar "repeat") (ELit (LInt 8191))) (ELit (LString "a")))))) (EVar "longLine")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "🐟"))))) (EVar "unicode")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "z"))))) (EVar "final")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "foldObserved" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "F.FileError") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Int")))))))
(DFunDef false "foldObserved" ((PVar "seen") (PVar "expected") (PVar "acc") (PVar "line")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString "c"))) (EApp (EVar "Err") (EVar "expected")) (EApp (EVar "Ok") (EBinOp "+" (EVar "acc") (ELit (LInt 1))))))))
(DTypeSig false "foldLineChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "foldLineChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "fold-lines.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 10)) (ELit (LInt 98)) (ELit (LInt 10)) (ELit (LInt 99)) (ELit (LInt 10)) (ELit (LInt 100)) (ELit (LInt 10)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "String"))))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "stop")))))) (DoLet false false (PVar "folded") (EApp (EApp (EApp (EVar "F.foldLines") (EVar "reader")) (EApp (EApp (EVar "foldObserved") (EVar "seen")) (EVar "expected"))) (ELit (LInt 5)))) (DoLet false false (PVar "visited") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))) (DoLet false false (PVar "next") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "seek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (ELit (LInt 0)))) (DoLet false false (PVar "full") (EApp (EApp (EApp (EVar "F.foldLines") (EVar "reader")) (ELam ((PVar "acc") (PVar "line")) (EApp (EVar "Ok") (EBinOp "++" (EVar "acc") (EVar "line"))))) (ELit (LString "initial:")))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "folded")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))) (EVar "visited")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "d"))))) (EVar "next")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "seek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "initial:abcd")))) (EVar "full")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "longRecordChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "longRecordChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "long-record.txt")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 150002))) (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 150000))) (ELit (LInt 10)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 150001))) (ELit (LInt 120)) (ELit (LInt 97))))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "second") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EApp (EVar "repeat") (ELit (LInt 150000))) (ELit (LString "a")))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "x"))))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "unicodeBoundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "unicodeBoundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "unicode-boundary.txt")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 8197))) (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 8191))) (ELit (LInt 97)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8191))) (ELit (LInt 240)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8192))) (ELit (LInt 159)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8193))) (ELit (LInt 144)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8194))) (ELit (LInt 159)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8195))) (ELit (LInt 10)) (ELit (LInt 120))))))))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "next") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 8191))) (ELit (LString "a"))) (ELit (LString "🐟")))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "x"))))) (EVar "next")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "manyLinesChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "manyLinesChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "many-lines.txt")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 60000))) (ELam ((PVar "i")) (EIf (EApp (EVar "isEven") (EVar "i")) (ELit (LInt 120)) (ELit (LInt 10)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EVar "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "count") (EApp (EApp (EApp (EVar "F.foldLines") (EVar "reader")) (ELam ((PVar "n") PWild) (EApp (EVar "Ok") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LInt 0)))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 30000)))) (EVar "count")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTest false "delimiter reads retain the delimiter and share the byte cursor" (EApp (EVar "withScratchDir") (EVar "delimiterChecks")))
(DTest false "line reads handle empty lines, CRLF, and unterminated input" (EApp (EVar "withScratchDir") (EVar "lineChecks")))
(DTest false "an empty file returns no line or delimited record" (EApp (EVar "withScratchDir") (EVar "emptyLineChecks")))
(DTest false "invalid UTF-8 consumes its line and permits reading the next" (EApp (EVar "withScratchDir") (EVar "invalidLineChecks")))
(DTest false "line reads cross buffer boundaries without losing UTF-8 or CRLF" (EApp (EVar "withScratchDir") (EVar "recordBoundaryChecks")))
(DTest false "line folds stop at callback errors and leave the next line unread" (EApp (EVar "withScratchDir") (EVar "foldLineChecks")))
(DTest false "a line larger than several buffers is read in full" (EApp (EVar "withScratchDir") (EVar "longRecordChecks")))
(DTest false "a UTF-8 character can straddle the buffer boundary" (EApp (EVar "withScratchDir") (EVar "unicodeBoundaryChecks")))
(DTest false "line folds consume a long file without exhausting the stack" (EApp (EVar "withScratchDir") (EVar "manyLinesChecks")))
(DTypeSig false "ramp" (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "ramp" ((PVar "n")) (EApp (EApp (EVar "A.makeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "bitAnd") (EVar "i")) (ELit (LInt 255))))))
(DTypeSig false "bigBytes" (TyApp (TyCon "Array") (TyCon "Int")))
(DFunDef false "bigBytes" () (EApp (EVar "ramp") (ELit (LInt 200000))))
(DTypeSig false "misalignedVerdict" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Bool")))))))
(DFunDef false "misalignedVerdict" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "F.withReader") (EVar "a")) (ELam ((PVar "ra")) (EApp (EApp (EVar "F.withReader") (EVar "b")) (ELam ((PVar "rb")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "rb")) (ELit (LInt 100)))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "sameBlocks") (EVar "ra")) (EVar "rb"))))))))))
(DTest false "sameBlocks compares readers that return blocks of different lengths" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoLet false false (PVar "content") (EApp (EVar "ramp") (ELit (LInt 30000)))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "content")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EApp (EVar "A.concat") (EArrayLit (EApp (EApp (EVar "A.make") (ELit (LInt 100))) (ELit (LInt 7))) (EVar "content")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (EVar "True")))) (EApp (EApp (EVar "misalignedVerdict") (EVar "a")) (EVar "b"))))))))))))
(DTest false "sameBlocks finds a difference after blocks of different lengths" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoLet false false (PVar "content") (EApp (EVar "ramp") (ELit (LInt 30000)))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "content")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EApp (EVar "A.concat") (EArrayLit (EApp (EApp (EVar "A.make") (ELit (LInt 100))) (ELit (LInt 7))) (EApp (EApp (EVar "A.take") (ELit (LInt 29999))) (EVar "content")) (EArrayLit (ELit (LInt 0)))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (EVar "False")))) (EApp (EApp (EVar "misalignedVerdict") (EVar "a")) (EVar "b"))))))))))))
(DTest false "readBoth of a file and its own prefix is Ok False in both orders" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "bigBytes")) (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EApp (EApp (EVar "A.take") (ELit (LInt 150000))) (EVar "bigBytes")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EVar "readBoth") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EVar "readBoth") (EVar "b")) (EVar "a")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTypeSig false "appendBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))
(DFunDef false "appendBytes" ((PVar "path") (PVar "xs")) (EApp (EApp (EVar "F.withAppender") (EVar "path")) (ELam ((PVar "appender")) (EApp (EApp (EVar "F.write") (EVar "appender")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "xs"))))))
(DTypeSig false "readWithReader" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DFunDef false "readWithReader" ((PVar "path")) (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 100)))))))
(DTypeSig false "appenderCreateChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderCreateChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-new.bin")))) (DoLet false false (PVar "appended") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "appended")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "appenderTwiceChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderTwiceChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-twice.bin")))) (DoLet false false (PVar "first") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "second") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 3))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "appenderAfterWriterChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderAfterWriterChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-after-writer.bin")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 7)) (ELit (LInt 8)))))))) (DoLet false false (PVar "appended") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 9))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "appended")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "appenderBinaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderBinaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-binary.bin")))) (DoLet false false (PVar "first") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 255)) (ELit (LInt 254)) (ELit (LInt 0)) (ELit (LInt 128))))) (DoLet false false (PVar "second") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 192)) (ELit (LInt 193)) (ELit (LInt 0))))) (DoLet false false (PVar "expected") (EArrayLit (ELit (LInt 255)) (ELit (LInt 254)) (ELit (LInt 0)) (ELit (LInt 128)) (ELit (LInt 192)) (ELit (LInt 193)) (ELit (LInt 0)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "expected"))) (EApp (EVar "readFileBytes") (EVar "path"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "expected"))) (EApp (EVar "readWithReader") (EVar "path"))))))))
(DTypeSig false "appenderSeekChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderSeekChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-seek.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "appended") (EApp (EApp (EVar "F.withAppender") (EVar "path")) (ELam ((PVar "appender")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.seekWriter") (EVar "appender")) (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "appender")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 4)))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "appended")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))))))
(DTypeSig false "appenderLargeChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderLargeChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-large.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 20000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "first") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 1))))) (DoLet false false (PVar "second") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EVar "payload"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "A.concat") (EArrayLit (EArrayLit (ELit (LInt 1))) (EVar "payload"))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTest false "appending to a missing file creates it" (EApp (EVar "withScratchDir") (EVar "appenderCreateChecks")))
(DTest false "appending twice keeps the first bytes and adds the second" (EApp (EVar "withScratchDir") (EVar "appenderTwiceChecks")))
(DTest false "appending after a writer keeps what the writer wrote" (EApp (EVar "withScratchDir") (EVar "appenderAfterWriterChecks")))
(DTest false "bytes that are not UTF-8 survive appending" (EApp (EVar "withScratchDir") (EVar "appenderBinaryChecks")))
(DTest false "a seek on an appender does not move where its writes land" (EApp (EVar "withScratchDir") (EVar "appenderSeekChecks")))
(DTest false "an append larger than the buffer lands after the existing bytes" (EApp (EVar "withScratchDir") (EVar "appenderLargeChecks")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("file") "F"))
(DUse false (UseGroup ("file") ((mem "readBoth" false) (mem "sameBlocks" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("path") ((mem "joinPath" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "fail" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DTypeSig false "readerChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "readerChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "reader.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "second") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 3))))) (DoLet false false (PVar "seek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (ELit (LInt 1)))) (DoLet false false (PVar "afterSeek") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20))))) (DoLet false false (PVar "eof") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "negative") (EApp (EApp (EVar "F.read") (EVar "reader")) (EUnOp "-" (ELit (LInt 1))))) (DoLet false false (PVar "badSeek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (EUnOp "-" (ELit (LInt 1))))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoLet false false (PVar "afterClose") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 0))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "seek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255))))) (EVar "afterSeek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "negative")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "badSeek")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "afterClose")))))))))))))))
(DTypeSig false "getError" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "e"))))
(DFunDef false "getError" ((PCon "Err" (PVar "e"))) (EApp (EVar "Some") (EVar "e")))
(DFunDef false "getError" ((PCon "Ok" PWild)) (EVar "None"))
(DTypeSig false "writerChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer.bin")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 254)) (ELit (LInt 255)))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.seekWriter") (EVar "writer")) (ELit (LInt 1)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 10)) (ELit (LInt 11)))))))))))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 0)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 3)) (ELit (LInt 254)) (ELit (LInt 255))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "missingChecks" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Expectation"))))
(DFunDef false "missingChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "missing")))) (DoExpr (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "opened a missing file")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "F.NotFound")) (EFieldAccess (EVar "e") "kind")) (EApp (EApp (EVar "expectEqual") (EVar "path")) (EFieldAccess (EVar "e") "path")) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "message"))) (ELit (LString "")))) (EApp (EMethodRef "display") (EVar "e"))))))))))
(DTypeSig false "boundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "boundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "boundary.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 8205))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "actual") (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 8190)))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20)))) (ELam ((PVar "second")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 20)))) (ELam ((PVar "third")) (EApp (EVar "Ok") (ETuple (EApp (EVar "B.toArray") (EVar "first")) (EApp (EVar "B.toArray") (EVar "second")) (EApp (EVar "B.toArray") (EVar "third"))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 0))) (ELit (LInt 8190))) (EVar "payload")) (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 8190))) (ELit (LInt 8192))) (EVar "payload")) (EApp (EApp (EApp (EVar "A.sliceClamped") (ELit (LInt 8192))) (ELit (LInt 8205))) (EVar "payload"))))) (EVar "actual")))))))))
(DTypeSig false "writerBoundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerBoundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer-boundary.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 150000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "bytes") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "payload"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EApp (EVar "B.take") (ELit (LInt 5000))) (EVar "bytes")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EApp (EVar "B.drop") (ELit (LInt 5000))) (EVar "bytes")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "payload"))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "handleChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "handleChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "handles.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 5)) (ELit (LInt 6)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "F.openReader") (EVar "path")) (EApp (EVar "F.openReader") (EVar "path")) (EApp (EVar "F.openReader") (EVar "path"))) (arm (PTuple (PCon "Ok" (PVar "first")) (PCon "Ok" (PVar "middle")) (PCon "Ok" (PVar "last"))) () (EBlock (DoLet false false (PVar "firstByte") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "first")) (ELit (LInt 1))))) (DoLet false false (PVar "middleClosed") (EApp (EVar "F.closeReader") (EVar "middle"))) (DoLet false false (PVar "reopened") (EApp (EVar "F.openReader") (EVar "path"))) (DoLet false false (PVar "stale") (EApp (EApp (EVar "F.read") (EVar "middle")) (ELit (LInt 1)))) (DoLet false false (PVar "lastByte") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "last")) (ELit (LInt 1))))) (DoLet false false (PTuple (PVar "reopenByte") (PVar "reopenClosed")) (EMatch (EVar "reopened") (arm (PCon "Err" (PVar "e")) () (ETuple (EApp (EVar "Err") (EVar "e")) (EApp (EVar "Err") (EVar "e")))) (arm (PCon "Ok" (PVar "fresh")) () (EBlock (DoLet false false (PVar "result") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "fresh")) (ELit (LInt 1))))) (DoExpr (ETuple (EVar "result") (EApp (EVar "F.closeReader") (EVar "fresh")))))))) (DoLet false false (PVar "firstClosed") (EApp (EVar "F.closeReader") (EVar "first"))) (DoLet false false (PVar "lastClosed") (EApp (EVar "F.closeReader") (EVar "last"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "firstByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "middleClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "stale")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "lastByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 5))))) (EVar "reopenByte")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "reopenClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "firstClosed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "lastClosed"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "could not open the independent readers"))))))))))
(DTypeSig false "readManyOpen" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Int"))))))
(DFunDef false "readManyOpen" (PWild (PLit (LInt 0))) (EApp (EVar "Ok") (ELit (LInt 0))))
(DFunDef false "readManyOpen" ((PVar "path") (PVar "count")) (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readManyOpen") (EVar "path")) (EBinOp "-" (EDictApp "count") (ELit (LInt 1))))) (ELam ((PVar "nested")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))) (ELam ((PVar "bytes")) (EApp (EVar "Ok") (EBinOp "+" (EVar "nested") (EApp (EVar "B.length") (EVar "bytes")))))))))))
(DTypeSig false "manyHandlesCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "manyHandlesCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "many-handles.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 42)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 128)))) (EApp (EApp (EVar "readManyOpen") (EVar "path")) (ELit (LInt 128)))))))))
(DTypeSig false "readerCleanupCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "readerCleanupCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "reader-cleanup.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 42)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "saved") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "callback")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "saved")) (EApp (EVar "Some") (EVar "reader"))) (EAnnot (EApp (EVar "Err") (EVar "expected")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))) (DoLet false false (PVar "after") (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "saved"))) (ELam ((PVar "reader")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1)))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EVar "after")))))))))))
(DTypeSig false "writerCleanupCheck" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "writerCleanupCheck" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "writer-cleanup.bin")))) (DoLet false false (PVar "saved") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "callback")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "saved")) (EApp (EVar "Some") (EVar "writer"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 42)))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EAnnot (EApp (EVar "Err") (EVar "expected")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))))))) (DoLet false false (PVar "after") (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "saved"))) (ELam ((PVar "writer")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 1)))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EVar "after")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 42))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTest false "buffered reads, seeking, and closed readers" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "readerChecks") (EVar "dir")) (EApp (EVar "readerCleanupCheck") (EVar "dir")))))))
(DTest false "buffered writes flush on seek and close" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "writerChecks") (EVar "dir")) (EApp (EVar "writerCleanupCheck") (EVar "dir")))))))
(DTest false "readBytes gives the whole file, past several blocks" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "whole.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 200005))) (ELam ((PVar "i")) (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7))) (ELit (LInt 256)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "payload")))) (EApp (EVar "F.readBytes") (EVar "path"))))))))))
(DTest false "readBytes of an empty file is the empty bytes" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "empty.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (EVar "B.length")) (EApp (EVar "F.readBytes") (EVar "path")))))))))))
(DTest false "readBytes of a directory or a missing path names it and says why" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "missing")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ETuple (EVar "F.WrongKind") (EVar "dir"))) (EApp (EVar "Some") (ETuple (EVar "F.NotFound") (EVar "missing"))))) (EListLit (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "path")))) (EApp (EVar "getError") (EApp (EVar "F.readBytes") (EVar "dir")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "path")))) (EApp (EVar "getError") (EApp (EVar "F.readBytes") (EVar "missing")))))))))))
(DTest false "opening a missing file reports its kind and its path" (EApp (EVar "withScratchDir") (EVar "missingChecks")))
(DTest false "reading crosses the internal buffer boundary" (EApp (EVar "withScratchDir") (EVar "boundaryChecks")))
(DTest false "writes larger than the buffer retain every byte" (EApp (EVar "withScratchDir") (EVar "writerBoundaryChecks")))
(DTest false "closing and reopening preserves independent stream identities" (EApp (EVar "withScratchDir") (EVar "handleChecks")))
(DTest false "many streams remain usable after registry growth" (EApp (EVar "withScratchDir") (EVar "manyHandlesCheck")))
(DTypeSig false "delimiterChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "delimiterChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "delimited.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 0)) (ELit (LInt 255)) (ELit (LInt 44)) (ELit (LInt 44)) (ELit (LInt 65)) (ELit (LInt 66)) (ELit (LInt 44)) (ELit (LInt 67)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "second") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "raw") (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 1))))) (DoLet false false (PVar "third") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "last") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "eof") (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44)))) (DoLet false false (PVar "seek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (ELit (LInt 2)))) (DoLet false false (PVar "reread") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "B.toArray"))) (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44))))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoLet false false (PVar "afterClose") (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 44)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 0)) (ELit (LInt 255)) (ELit (LInt 44)))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 44)))))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 65))))) (EVar "raw")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 66)) (ELit (LInt 44)))))) (EVar "third")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 67)))))) (EVar "last")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "seek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EArrayLit (ELit (LInt 44)))))) (EVar "reread")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "afterClose")))))))))))))))
(DTypeSig false "lineChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "lineChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "lines.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 10)) (ELit (LInt 97)) (ELit (LInt 13)) (ELit (LInt 10)) (ELit (LInt 10)) (ELit (LInt 98)) (ELit (LInt 13)) (ELit (LInt 99)) (ELit (LInt 10)) (ELit (LInt 120)) (ELit (LInt 13)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "empty") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "crlf") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "blank") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "embeddedCR") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "finalCR") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoLet false false (PVar "afterClose") (EApp (EVar "F.readLine") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString ""))))) (EMethodRef "empty")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "a"))))) (EVar "crlf")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString ""))))) (EVar "blank")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "b\rc"))))) (EVar "embeddedCR")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "x\r"))))) (EVar "finalCR")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.Closed"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "afterClose")))))))))))))))
(DTypeSig false "emptyLineChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "emptyLineChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "empty.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "line") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "bytes") (EApp (EApp (EVar "F.readUntil") (EVar "reader")) (ELit (LInt 10)))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "line")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "bytes")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "invalidLineChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "invalidLineChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "invalid-lines.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 175)) (ELit (LInt 10)) (ELit (LInt 111)) (ELit (LInt 107)) (ELit (LInt 10)) (ELit (LInt 226)) (ELit (LInt 130)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "invalid") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "next") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "truncated") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "invalid")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "ok"))))) (EVar "next")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "F.InvalidInput"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "getError") (EVar "truncated")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "recordBoundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "recordBoundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "record-boundary.txt")))) (DoLet false false (PVar "first") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 8191))) (ELam (PWild) (ELit (LInt 97))))) (DoLet false false (PVar "payload") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "first")) (EListLit (ELit (LInt 13)) (ELit (LInt 10)) (ELit (LInt 240)) (ELit (LInt 159)) (ELit (LInt 144)) (ELit (LInt 159)) (ELit (LInt 10)) (ELit (LInt 122)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "longLine") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "unicode") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "final") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EApp (EVar "repeat") (ELit (LInt 8191))) (ELit (LString "a")))))) (EVar "longLine")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "🐟"))))) (EVar "unicode")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "z"))))) (EVar "final")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "foldObserved" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "F.FileError") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Int")))))))
(DFunDef false "foldObserved" ((PVar "seen") (PVar "expected") (PVar "acc") (PVar "line")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString "c"))) (EApp (EVar "Err") (EVar "expected")) (EApp (EVar "Ok") (EBinOp "+" (EVar "acc") (ELit (LInt 1))))))))
(DTypeSig false "foldLineChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "foldLineChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "fold-lines.txt")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 10)) (ELit (LInt 98)) (ELit (LInt 10)) (ELit (LInt 99)) (ELit (LInt 10)) (ELit (LInt 100)) (ELit (LInt 10)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "String"))))) (DoLet false false (PVar "expected") (ERecordCreate "F.FileError" ((fa "kind" (EVar "F.InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "stop")))))) (DoLet false false (PVar "folded") (EApp (EApp (EApp (EVar "F.foldLines") (EVar "reader")) (EApp (EApp (EVar "foldObserved") (EVar "seen")) (EVar "expected"))) (ELit (LInt 5)))) (DoLet false false (PVar "visited") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))) (DoLet false false (PVar "next") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "seek") (EApp (EApp (EVar "F.seekReader") (EVar "reader")) (ELit (LInt 0)))) (DoLet false false (PVar "full") (EApp (EApp (EApp (EVar "F.foldLines") (EVar "reader")) (ELam ((PVar "acc") (PVar "line")) (EApp (EVar "Ok") (EBinOp "++" (EVar "acc") (EVar "line"))))) (ELit (LString "initial:")))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "expected"))) (EVar "folded")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))) (EVar "visited")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "d"))))) (EVar "next")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "seek")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "initial:abcd")))) (EVar "full")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "longRecordChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "longRecordChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "long-record.txt")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 150002))) (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 150000))) (ELit (LInt 10)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 150001))) (ELit (LInt 120)) (ELit (LInt 97))))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "second") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EApp (EVar "repeat") (ELit (LInt 150000))) (ELit (LString "a")))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "x"))))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "unicodeBoundaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "unicodeBoundaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "unicode-boundary.txt")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 8197))) (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 8191))) (ELit (LInt 97)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8191))) (ELit (LInt 240)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8192))) (ELit (LInt 159)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8193))) (ELit (LInt 144)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8194))) (ELit (LInt 159)) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 8195))) (ELit (LInt 10)) (ELit (LInt 120))))))))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "first") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "next") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 8191))) (ELit (LString "a"))) (ELit (LString "🐟")))))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "x"))))) (EVar "next")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTypeSig false "manyLinesChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "manyLinesChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "many-lines.txt")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 60000))) (ELam ((PVar "i")) (EIf (EApp (EVar "isEven") (EVar "i")) (ELit (LInt 120)) (ELit (LInt 10)))))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "payload")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "F.openReader") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EApp (EMethodRef "debug") (EVar "e")))) (arm (PCon "Ok" (PVar "reader")) () (EBlock (DoLet false false (PVar "count") (EApp (EApp (EApp (EVar "F.foldLines") (EVar "reader")) (ELam ((PVar "n") PWild) (EApp (EVar "Ok") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LInt 0)))) (DoLet false false (PVar "eof") (EApp (EVar "F.readLine") (EVar "reader"))) (DoLet false false (PVar "closed") (EApp (EVar "F.closeReader") (EVar "reader"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 30000)))) (EDictApp "count")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EVar "eof")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "closed")))))))))))))
(DTest false "delimiter reads retain the delimiter and share the byte cursor" (EApp (EVar "withScratchDir") (EVar "delimiterChecks")))
(DTest false "line reads handle empty lines, CRLF, and unterminated input" (EApp (EVar "withScratchDir") (EVar "lineChecks")))
(DTest false "an empty file returns no line or delimited record" (EApp (EVar "withScratchDir") (EVar "emptyLineChecks")))
(DTest false "invalid UTF-8 consumes its line and permits reading the next" (EApp (EVar "withScratchDir") (EVar "invalidLineChecks")))
(DTest false "line reads cross buffer boundaries without losing UTF-8 or CRLF" (EApp (EVar "withScratchDir") (EVar "recordBoundaryChecks")))
(DTest false "line folds stop at callback errors and leave the next line unread" (EApp (EVar "withScratchDir") (EVar "foldLineChecks")))
(DTest false "a line larger than several buffers is read in full" (EApp (EVar "withScratchDir") (EVar "longRecordChecks")))
(DTest false "a UTF-8 character can straddle the buffer boundary" (EApp (EVar "withScratchDir") (EVar "unicodeBoundaryChecks")))
(DTest false "line folds consume a long file without exhausting the stack" (EApp (EVar "withScratchDir") (EVar "manyLinesChecks")))
(DTypeSig false "ramp" (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "ramp" ((PVar "n")) (EApp (EApp (EVar "A.makeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "bitAnd") (EVar "i")) (ELit (LInt 255))))))
(DTypeSig false "bigBytes" (TyApp (TyCon "Array") (TyCon "Int")))
(DFunDef false "bigBytes" () (EApp (EVar "ramp") (ELit (LInt 200000))))
(DTypeSig false "misalignedVerdict" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Bool")))))))
(DFunDef false "misalignedVerdict" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "F.withReader") (EVar "a")) (ELam ((PVar "ra")) (EApp (EApp (EVar "F.withReader") (EVar "b")) (ELam ((PVar "rb")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.read") (EVar "rb")) (ELit (LInt 100)))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "sameBlocks") (EVar "ra")) (EVar "rb"))))))))))
(DTest false "sameBlocks compares readers that return blocks of different lengths" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoLet false false (PVar "content") (EApp (EVar "ramp") (ELit (LInt 30000)))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "content")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EApp (EVar "A.concat") (EArrayLit (EApp (EApp (EVar "A.make") (ELit (LInt 100))) (ELit (LInt 7))) (EVar "content")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (EVar "True")))) (EApp (EApp (EVar "misalignedVerdict") (EVar "a")) (EVar "b"))))))))))))
(DTest false "sameBlocks finds a difference after blocks of different lengths" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoLet false false (PVar "content") (EApp (EVar "ramp") (ELit (LInt 30000)))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "content")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EApp (EVar "A.concat") (EArrayLit (EApp (EApp (EVar "A.make") (ELit (LInt 100))) (ELit (LInt 7))) (EApp (EApp (EVar "A.take") (ELit (LInt 29999))) (EVar "content")) (EArrayLit (ELit (LInt 0)))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Ok") (EVar "False")))) (EApp (EApp (EVar "misalignedVerdict") (EVar "a")) (EVar "b"))))))))))))
(DTest false "readBoth of a file and its own prefix is Ok False in both orders" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "a.bin")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "b.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "a")) (EVar "bigBytes")) (EApp (EApp (EVar "writeFileBytes") (EVar "b")) (EApp (EApp (EVar "A.take") (ELit (LInt 150000))) (EVar "bigBytes")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EVar "readBoth") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EApp (EVar "readBoth") (EVar "b")) (EVar "a")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTypeSig false "appendBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyCon "Unit"))))))
(DFunDef false "appendBytes" ((PVar "path") (PVar "xs")) (EApp (EApp (EVar "F.withAppender") (EVar "path")) (ELam ((PVar "appender")) (EApp (EApp (EVar "F.write") (EVar "appender")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "xs"))))))
(DTypeSig false "readWithReader" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "F.FileError")) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DFunDef false "readWithReader" ((PVar "path")) (EApp (EApp (EVar "F.withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EMethodRef "map") (EVar "B.toArray")) (EApp (EApp (EVar "F.read") (EVar "reader")) (ELit (LInt 100)))))))
(DTypeSig false "appenderCreateChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderCreateChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-new.bin")))) (DoLet false false (PVar "appended") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "appended")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "appenderTwiceChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderTwiceChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-twice.bin")))) (DoLet false false (PVar "first") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "second") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 3))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "appenderAfterWriterChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderAfterWriterChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-after-writer.bin")))) (DoLet false false (PVar "written") (EApp (EApp (EVar "F.withWriter") (EVar "path")) (ELam ((PVar "writer")) (EApp (EApp (EVar "F.write") (EVar "writer")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 7)) (ELit (LInt 8)))))))) (DoLet false false (PVar "appended") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 9))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "written")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "appended")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTypeSig false "appenderBinaryChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderBinaryChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-binary.bin")))) (DoLet false false (PVar "first") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 255)) (ELit (LInt 254)) (ELit (LInt 0)) (ELit (LInt 128))))) (DoLet false false (PVar "second") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 192)) (ELit (LInt 193)) (ELit (LInt 0))))) (DoLet false false (PVar "expected") (EArrayLit (ELit (LInt 255)) (ELit (LInt 254)) (ELit (LInt 0)) (ELit (LInt 128)) (ELit (LInt 192)) (ELit (LInt 193)) (ELit (LInt 0)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "expected"))) (EApp (EVar "readFileBytes") (EVar "path"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "expected"))) (EApp (EVar "readWithReader") (EVar "path"))))))))
(DTypeSig false "appenderSeekChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderSeekChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-seek.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "appended") (EApp (EApp (EVar "F.withAppender") (EVar "path")) (ELam ((PVar "appender")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "F.seekWriter") (EVar "appender")) (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "F.write") (EVar "appender")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 4)))))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "appended")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))))))
(DTypeSig false "appenderLargeChecks" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "appenderLargeChecks" ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "joinPath") (EVar "dir")) (ELit (LString "appended-large.bin")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 20000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "first") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EArrayLit (ELit (LInt 1))))) (DoLet false false (PVar "second") (EApp (EApp (EVar "appendBytes") (EVar "path")) (EVar "payload"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EVar "second")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "A.concat") (EArrayLit (EArrayLit (ELit (LInt 1))) (EVar "payload"))))) (EApp (EVar "readFileBytes") (EVar "path"))))))))
(DTest false "appending to a missing file creates it" (EApp (EVar "withScratchDir") (EVar "appenderCreateChecks")))
(DTest false "appending twice keeps the first bytes and adds the second" (EApp (EVar "withScratchDir") (EVar "appenderTwiceChecks")))
(DTest false "appending after a writer keeps what the writer wrote" (EApp (EVar "withScratchDir") (EVar "appenderAfterWriterChecks")))
(DTest false "bytes that are not UTF-8 survive appending" (EApp (EVar "withScratchDir") (EVar "appenderBinaryChecks")))
(DTest false "a seek on an appender does not move where its writes land" (EApp (EVar "withScratchDir") (EVar "appenderSeekChecks")))
(DTest false "an append larger than the buffer lands after the existing bytes" (EApp (EVar "withScratchDir") (EVar "appenderLargeChecks")))
