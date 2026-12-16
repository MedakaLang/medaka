# META
source_lines=547
stages=DESUGAR,MARK
# SOURCE
{- | Scoped binary file access with explicit read and write failures.

   A reader or writer stays open until closed. `withReader` and `withWriter`
   close it after the callback returns, including when the callback returns an
   error. Every read, write and seek checks the current authority for its path.
   Each handle has one logical owner. Callers sharing a handle across threads
   must serialize its operations, including close.
   These examples read the first block, read the first line, or count the lines.

   ```medaka
   import file as F
   import bytes.{Bytes}

   firstBlock : (path : String) -> <FileRead path> Result F.FileError Bytes
   firstBlock path = F.withReader path (reader => F.read reader 4096)

   firstLine : (path : String) -> <FileRead path> Result F.FileError (Option String)
   firstLine path = F.withReader path F.readLine

   countLines : (path : String) -> <FileRead path> Result F.FileError Int
   countLines path = F.withReader path (r => F.foldLines r (n _ => Ok (n + 1)) 0)

   main = println (debug (countLines "input.txt"))
   ```

   A writer can call `write` repeatedly and use `flush` to report a buffered
   write failure before closing. Both scoped operations report a close failure
   when the callback succeeded. `FileError.kind` gives a portable category,
   `FileError.path` names the file the failure is about and `FileError.message`
   carries the host's detail. `display` renders an error as `path: message`.

   Stream operations run in native programs, native tests and `medaka run`.
   The Wasm target does not provide stream handles, and its target check
   rejects programs that reach them.
   -}

import bytebuilder.{Builder, buildBytes, emitBytes, newBuilder}
import bytes as B
import bytes.{Bytes}
import list.{reverse}

-- | The portable category of a file operation failure.
public export data FileErrorKind =
  | NotFound
  | PermissionDenied
  | AlreadyExists
  | InvalidInput
  | WrongKind
  | Closed
  | Other
  deriving (Eq, Debug)

-- | A file error with a portable category, the path it is about and the host's diagnostic.
public export data FileError = FileError {
  kind : FileErrorKind,
  path : String,
  message : String,
} deriving (Eq, Debug)

-- | `display` renders the path and the host's diagnostic.
export impl Display FileError where
  display e = "\{e.path}: \{e.message}"

-- > display (FileError { kind = NotFound, path = "in.txt", message = "No such file or directory" })
-- "in.txt: No such file or directory"

errorKind : Int -> FileErrorKind
errorKind 1 = NotFound
errorKind 2 = PermissionDenied
errorKind 3 = AlreadyExists
errorKind 4 = InvalidInput
errorKind 5 = WrongKind
errorKind 6 = Closed
errorKind _ = Other

fileError : String -> (Int, String) -> FileError
fileError path (kind, message) =
  FileError { kind = errorKind kind, path = path, message = message }

-- | An open byte reader, with the authority of its path.
export data Reader (path : Authority FileRead) =
  Reader (String @path) Int (Ref (Bytes, Int))

-- | An open byte writer, with the authority of its path.
export data Writer (path : Authority FileWrite) =
  Writer (String @path) Int (Ref (List Bytes, Int))

-- | Opens a file for reading.
export
openReader : (path : String) -> <FileRead path> Result FileError (Reader path)
openReader path =
  mapErr
    (fileError path)
    (map
      (token => Reader path token (Ref (B.fromArrayAssumeByteDomain [||], 0)))
      (fileOpenReadRaw path))

-- | Opens a file for writing, creating it if needed and truncating its contents.
export
openWriter : (path : String) -> <FileWrite path> Result FileError (Writer path)
openWriter path =
  mapErr
    (fileError path)
    (map (token => Writer path token (Ref ([], 0))) (fileOpenWriteRaw path))

{- | Opens a file for appending, creating it if needed.

   Every write goes to the end of the file, whatever offset `seekWriter` last
   set. -}
export
openAppender : (path : String) ->
  <FileWrite path> Result FileError (Writer path)
openAppender path =
  mapErr
    (fileError path)
    (map (token => Writer path token (Ref ([], 0))) (fileOpenAppendRaw path))

{- | Reads up to `count` bytes. A read may return fewer bytes than requested.
   An empty result means end of file when `count` is positive. A zero count
   returns empty bytes, and a negative count is an error. -}
export
read : Reader p -> Int -> <FileRead p> Result FileError Bytes
read (Reader path token buffer) count =
  if count < 0 then
    Err FileError {
      kind = InvalidInput,
      path = path,
      message = "read count out of range",
    }
  else match fileReadRaw path token 0
    Err e => Err (fileError path e)
    Ok _ => readBuffered path token buffer count

readBuffered : (path : String) ->
  Int ->
  Ref (Bytes, Int) ->
  Int ->
  <FileRead path> Result FileError Bytes
readBuffered path token buffer count =
  if count == 0 then
    Ok (B.fromArrayAssumeByteDomain [||])
  else do
    _ <- refillReader path token buffer
    let (available, start) = !buffer
    let end = start + min count (B.length available - start)
    let () = buffer := (available, end)
    Ok (B.sliceClamped start end available)

-- Ensure that the shared buffer has unread bytes, or return False at EOF.
refillReader : (path : String) ->
  Int ->
  Ref (Bytes, Int) ->
  <FileRead path> Result FileError Bool
refillReader path token buffer =
  let (available, start) = !buffer
  if start < B.length available then
    Ok True
  else match fileReadRaw path token 8192
    Err error => Err (fileError path error)
    Ok raw =>
      let available = B.fromArrayAssumeByteDomain raw
      buffer := (available, 0)
      Ok (B.length available > 0)

-- | Reads through the next occurrence of a byte, including the delimiter.
--
-- Returns `None` at end of file when no bytes remain. A final unterminated
-- record is returned once. The reader retains bytes after the delimiter for
-- the next operation, so this can be mixed with `read` and `seekReader`.
-- Memory usage grows with the record being read. On an I/O failure, bytes
-- already consumed from the reader are not restored.
export
readUntil : Reader p -> U8 -> <FileRead p> Result FileError (Option Bytes)
readUntil (Reader path token buffer) delimiter = do
  _ <- mapErr (fileError path) (fileReadRaw path token 0)
  ready <- refillReader path token buffer
  if not ready then
    Ok None
  else
    let (available, start) = !buffer
    match B.elemIndexWithin start (B.length available) delimiter available
      Some i =>
        buffer := (available, i + 1)
        Ok (Some (B.sliceClamped start (i + 1) available))
      None => do
        let out = newBuilder ()
        let remaining =
          if start == 0 then
            available
          else
            B.sliceClamped start (B.length available) available
        let () = emitBytes remaining out
        let () = buffer := (available, B.length available)
        _ <- boundedSteps (readUntilStep path token buffer delimiter out) ()
        Ok (Some (buildBytes out))

-- A step consumes the current buffer and leaves any bytes past the delimiter
-- available for the next read.
readUntilStep : (path : String) ->
  Int ->
  Ref (Bytes, Int) ->
  U8 ->
  Builder ->
  Unit ->
  <FileRead path> Result FileError (ControlFlow Unit)
readUntilStep path token buffer delimiter out _ = do
  ready <- refillReader path token buffer
  if not ready then
    Ok (Break ())
  else
    let (available, start) = !buffer
    match B.elemIndexWithin start (B.length available) delimiter available
      Some i =>
        let () = emitBytes (B.sliceClamped start (i + 1) available) out
        buffer := (available, i + 1)
        Ok (Break ())
      None =>
        let () = emitBytes available out
        buffer := (available, B.length available)
        Ok (Continue ())

{- | Reads one UTF-8 line from a reader.

   The terminating LF and a CR immediately before it are removed. A final
   line without LF retains its bytes, including a trailing CR. An empty file
   has no lines and a trailing LF does not add an extra line. Malformed UTF-8
   returns `InvalidInput` after consuming the line, so reading may continue.
   The line and the reader's buffer occupy memory while the line is read. -}
export
readLine : Reader p -> <FileRead p> Result FileError (Option String)
readLine (reader@(Reader path _ _)) = do
  line <- readUntil reader 10
  match line
    None => Ok None
    Some bytes =>
      let n = B.length bytes
      let hasLF = B.get (n - 1) bytes == Some 10
      let end = if hasLF then n - 1 else n
      let end =
        if hasLF && B.get (end - 1) bytes == Some 13 then end - 1 else end
      let content = if end == n then bytes else B.sliceClamped 0 end bytes
      match B.decodeUtf8 content
        Some text => Ok (Some text)
        None => Err FileError {
          kind = InvalidInput,
          path = path,
          message = "line is not valid UTF-8",
        }

-- | Folds UTF-8 lines from left to right, stopping at the first failure.
--
-- The callback receives the accumulator and the next line, read as `readLine`
-- reads it: without its LF, and without a CR just before that LF, so a file
-- with CRLF line ends gives the same lines as one with LF. A callback error
-- is returned immediately, leaving the reader positioned after that line.
-- Each line is read and released before the next one is requested, apart from
-- values retained by the callback in its accumulator.
export
foldLines : Reader p ->
  (a -> String -> <FileRead p | e> Result FileError a) ->
  a ->
  <FileRead p | e> Result FileError a
foldLines reader f initial = boundedSteps (foldLinesStep reader f) initial

foldLinesStep : Reader p ->
  (a -> String -> <FileRead p | e> Result FileError a) ->
  a ->
  <FileRead p | e> Result FileError (ControlFlow a)
foldLinesStep reader f acc = do
  line <- readLine reader
  match line
    None => Ok (Break acc)
    Some text => map Continue (f acc text)

-- Short leaves and geometrically growing, balanced chunks keep the
-- evaluator's call depth bounded while retaining early termination.
boundedSteps : (a -> <e> Result FileError (ControlFlow a)) ->
  a ->
  <e> Result FileError a
boundedSteps step initial = more initial 16
  where
    more acc size = do
      progress <- boundedChunk step acc size
      match progress
        Break result => Ok result
        Continue result =>
          let nextSize = if size < 1073741824 then size * 2 else size
          more result nextSize

boundedChunk : (a -> <e> Result FileError (ControlFlow a)) ->
  a ->
  Int ->
  <e> Result FileError (ControlFlow a)
boundedChunk step initial size0 = go initial size0
  where
    go acc size =
      if size <= 16 then
        boundedLeaf step acc size
      else do
        let left = size / 2
        progress <- go acc left
        match progress
          Break result => Ok (Break result)
          Continue result => go result (size - left)

boundedLeaf : (a -> <e> Result FileError (ControlFlow a)) ->
  a ->
  Int ->
  <e> Result FileError (ControlFlow a)
boundedLeaf step initial count0 = go initial count0
  where
    go acc count =
      if count == 0 then
        Ok (Continue acc)
      else do
        progress <- step acc
        match progress
          Break result => Ok (Break result)
          Continue result => go result (count - 1)

{- | Buffers bytes to write, flushing when the buffer fills.
   Call `flush` or `closeWriter` to report a deferred write failure. A failure
   can occur after part of the input was written. After a host write failure
   the writer refuses further writes and seeks, and can still be closed.

   The bytes of one call are never split: they reach the file in one host
   write, together with whatever was buffered before them or on their own. So
   on a writer from `openAppender`, the bytes of one call land at the end of
   the file in one piece even while another process appends to it. -}
export
write : Writer p -> Bytes -> <FileWrite p> Result FileError Unit
write (writer@(Writer path token buffer)) bytes = do
  () <- writeBlock path token (B.fromArrayAssumeByteDomain [||])
  let (parts, size) = !buffer
  if B.length bytes == 0 then
    Ok ()
  else if B.length bytes <= 8192 - size then
    buffer := (bytes :: parts, size + B.length bytes)
    Ok ()
  else do
    () <- flush writer
    if B.length bytes >= 8192 then
      writeBlock path token bytes
    else
      buffer := ([bytes], B.length bytes)
      Ok ()

-- [bytes] to the stream [token] in one host write.
writeBlock : (path : String) ->
  Int ->
  Bytes ->
  <FileWrite path> Result FileError Unit
writeBlock path token bytes =
  mapErr
    (fileError path)
    (fileWriteBlockRaw path token (B.lendByteBlockUnsafe bytes))

-- | Writes buffered bytes to the file, reporting any failure. Does not call `fsync`.
export
flush : Writer p -> <FileWrite p> Result FileError Unit
flush (Writer path token buffer) =
  let (parts, _) = !buffer
  map
    (_ => buffer := ([], 0))
    (writeBlock path token (B.concat (reverse parts)))

-- | Moves the reader to an absolute byte offset from the start of the file.
export
seekReader : Reader p -> Int -> <FileRead p> Result FileError Unit
seekReader (Reader path token buffer) offset =
  match fileSeekReadRaw path token offset
    Err e => Err (fileError path e)
    Ok _ =>
      buffer := (B.fromArrayAssumeByteDomain [||], 0)
      Ok ()

{- | Flushes pending bytes, then moves the writer to an absolute byte offset
   from the start of the file. -}
export
seekWriter : Writer p -> Int -> <FileWrite p> Result FileError Unit
seekWriter (writer@(Writer path token _)) offset = do
  () <- flush writer
  mapErr (fileError path) (fileSeekWriteRaw path token offset)

-- | Closes the reader, reporting a close failure.
export
closeReader : Reader p -> <FileRead p> Result FileError Unit
closeReader (Reader path token _) =
  mapErr (fileError path) (fileCloseReadRaw path token)

-- | Closes the writer, reporting a close failure.
export
closeWriter : Writer p -> <FileWrite p> Result FileError Unit
closeWriter (writer@(Writer path token _)) =
  let flushed = flush writer
  let closed = mapErr (fileError path) (fileCloseWriteRaw path token)
  do
    () <- flushed
    closed

{- | Opens a reader, runs `body`, and closes it when `body` returns.
   A callback error takes precedence over a close error. -}
export
withReader : (path : String) ->
  (Reader path -> <FileRead path | e> Result FileError a) ->
  <FileRead path | e> Result FileError a
withReader path body = do
  reader <- openReader path
  let result = body reader
  let closed = closeReader reader
  value <- result
  map (_ => value) closed

{- | Opens a writer, runs `body`, and closes it when `body` returns.
   A callback error takes precedence over a close error. -}
export
withWriter : (path : String) ->
  (Writer path -> <FileWrite path | e> Result FileError a) ->
  <FileWrite path | e> Result FileError a
withWriter path body = do
  writer <- openWriter path
  let result = body writer
  let closed = closeWriter writer
  value <- result
  map (_ => value) closed

{- | Opens an appender, runs `body`, and closes it when `body` returns.
   A callback error takes precedence over a close error. -}
export
withAppender : (path : String) ->
  (Writer path -> <FileWrite path | e> Result FileError a) ->
  <FileWrite path | e> Result FileError a
withAppender path body = do
  writer <- openAppender path
  let result = body writer
  let closed = closeWriter writer
  value <- result
  map (_ => value) closed

{- | Whether two regular files hold the same bytes, links followed.

   Files of different sizes differ without being read. Otherwise both are read
   in blocks and the answer is `False` at the first block that differs, so a
   file is never held whole. A file against itself is `Ok True`.

   An `Err`'s `path` names the file it is about. A directory, or any other path that is not a regular file, is an `Err` of kind
   `WrongKind`, and a missing path is one of kind `NotFound`. Both files are
   closed on every path. -}
export
sameContent : (a : String) ->
  (b : String) ->
  <FileRead a, FileRead b> Result FileError Bool
sameContent a b = do
  sizeA <- regularFileSize a
  sizeB <- regularFileSize b
  if sizesDiffer sizeA sizeB then Ok False else readBoth a b

-- The size of a regular file. `None` when the host cannot examine the path:
-- opening it then reports why, in this module's own error.
regularFileSize : (path : String) ->
  <FileRead path> Result FileError (Option Int)
regularFileSize path = match statFile path
  Err _ => Ok None
  Ok (size, isDir, isFile, _) =>
    if isDir then
      Err (wrongKind path "Is a directory")
    else if isFile then
      Ok (Some size)
    else
      Err (wrongKind path "Not a regular file")

wrongKind : String -> String -> FileError
wrongKind path what =
  FileError { kind = WrongKind, path = path, message = what }

sizesDiffer : Option Int -> Option Int -> Bool
sizesDiffer (Some x) (Some y) = x /= y
sizesDiffer _ _ = False

-- The two readers are opened one inside the other. The comparison is the
-- `Ok` payload of each `withReader`, so both readers are closed before its
-- verdict is returned.
readBoth : (a : String) ->
  (b : String) ->
  <FileRead a, FileRead b> Result FileError Bool
readBoth a b = do
  verdict <- withReader a (ra => Ok (readSecond b ra))
  verdict

readSecond : (b : String) ->
  Reader p ->
  <FileRead p, FileRead b> Result FileError Bool
readSecond b ra = do
  verdict <- withReader b (rb => Ok (sameBlocks ra rb))
  verdict

-- Compares the two readers a block at a time. A reader may return fewer bytes
-- than asked for, so what one reader returned beyond the other's block is
-- carried to the next round as `heldA` or `heldB`. Both are empty only when
-- the previous round used its blocks up.
sameBlocks : Reader p ->
  Reader q ->
  <FileRead p, FileRead q> Result FileError Bool
sameBlocks ra rb = go empty empty
  where
    go heldA heldB = match nextBlock ra heldA
      Err e => Err e
      Ok blockA => match nextBlock rb heldB
        Err e => Err e
        Ok blockB =>
          let n = min (B.length blockA) (B.length blockB)
          if n == 0 then
            Ok (B.length blockA == B.length blockB)
          else if B.sliceClamped 0 n blockA /= B.sliceClamped 0 n blockB then
            Ok False
          else
            go
              (B.sliceClamped n (B.length blockA) blockA)
              (B.sliceClamped n (B.length blockB) blockB)

-- The bytes held over from the last round, or else the next block of the file.
nextBlock : Reader p -> Bytes -> <FileRead p> Result FileError Bytes
nextBlock reader held = if B.length held > 0 then Ok held else read reader 65536

{- | The whole file at `path` as bytes, links followed.

   The file is opened, read to its end and closed, on every path. A missing
   path is an `Err` of kind `NotFound`, and a directory one of kind
   `WrongKind`; the `Err`'s `path` names the file. Reading a file in pieces,
   or one too large to hold, is what `withReader` and `read` are for.

   > map B.length (readBytes "stdlib/no-such-read-bytes-file")
   Err (FileError { kind = NotFound, path = "stdlib/no-such-read-bytes-file", message = "No such file or directory" }) -}
export
readBytes : (path : String) -> <FileRead path> Result FileError Bytes
readBytes path = withReader path (reader => readToEnd reader [])

-- The rest of the reader's file, appended to the blocks already read (held
-- newest first).
readToEnd : Reader p -> List Bytes -> <FileRead p> Result FileError Bytes
readToEnd reader blocks = match read reader 65536
  Err e => Err e
  Ok block =>
    if B.length block == 0 then
      Ok (B.concat (reverse blocks))
    else
      readToEnd reader (block :: blocks)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytebuilder") ((mem "Builder" false) (mem "buildBytes" false) (mem "emitBytes" false) (mem "newBuilder" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "FileErrorKind" () ((variant "NotFound" (ConPos)) (variant "PermissionDenied" (ConPos)) (variant "AlreadyExists" (ConPos)) (variant "InvalidInput" (ConPos)) (variant "WrongKind" (ConPos)) (variant "Closed" (ConPos)) (variant "Other" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FileErrorKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple (PCon "PermissionDenied") (PCon "PermissionDenied")) () (EVar "True")) (arm (PTuple (PCon "AlreadyExists") (PCon "AlreadyExists")) () (EVar "True")) (arm (PTuple (PCon "InvalidInput") (PCon "InvalidInput")) () (EVar "True")) (arm (PTuple (PCon "WrongKind") (PCon "WrongKind")) () (EVar "True")) (arm (PTuple (PCon "Closed") (PCon "Closed")) () (EVar "True")) (arm (PTuple (PCon "Other") (PCon "Other")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FileErrorKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NotFound") () (ELit (LString "NotFound"))) (arm (PCon "PermissionDenied") () (ELit (LString "PermissionDenied"))) (arm (PCon "AlreadyExists") () (ELit (LString "AlreadyExists"))) (arm (PCon "InvalidInput") () (ELit (LString "InvalidInput"))) (arm (PCon "WrongKind") () (ELit (LString "WrongKind"))) (arm (PCon "Closed") () (ELit (LString "Closed"))) (arm (PCon "Other") () (ELit (LString "Other")))))))
(DData Public "FileError" () ((variant "FileError" (ConNamed (field "kind" (TyCon "FileErrorKind")) (field "path" (TyCon "String")) (field "message" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "FileError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FileError" ((rf "kind" (PVar "$der$a0")) (rf "path" (PVar "$der$a1")) (rf "message" (PVar "$der$a2"))) false) (PRec "FileError" ((rf "kind" (PVar "$der$b0")) (rf "path" (PVar "$der$b1")) (rf "message" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "FileError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FileError" ((rf "kind" (PVar "$der$a0")) (rf "path" (PVar "$der$a1")) (rf "message" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FileError {")) (ELit (LString " kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", path = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", message = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DImpl true "Display" ((TyCon "FileError")) () ((im "display" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "message"))) (ELit (LString ""))))))
(DTypeSig false "errorKind" (TyFun (TyCon "Int") (TyCon "FileErrorKind")))
(DFunDef false "errorKind" ((PLit (LInt 1))) (EVar "NotFound"))
(DFunDef false "errorKind" ((PLit (LInt 2))) (EVar "PermissionDenied"))
(DFunDef false "errorKind" ((PLit (LInt 3))) (EVar "AlreadyExists"))
(DFunDef false "errorKind" ((PLit (LInt 4))) (EVar "InvalidInput"))
(DFunDef false "errorKind" ((PLit (LInt 5))) (EVar "WrongKind"))
(DFunDef false "errorKind" ((PLit (LInt 6))) (EVar "Closed"))
(DFunDef false "errorKind" (PWild) (EVar "Other"))
(DTypeSig false "fileError" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "FileError"))))
(DFunDef false "fileError" ((PVar "path") (PTuple (PVar "kind") (PVar "message"))) (ERecordCreate "FileError" ((fa "kind" (EApp (EVar "errorKind") (EVar "kind"))) (fa "path" (EVar "path")) (fa "message" (EVar "message")))))
(DData Abstract "Reader" ("path") ((variant "Reader" (ConPos (TyQual (TyCon "String") "path") (TyCon "Int") (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int")))))) ())
(DData Abstract "Writer" ("path") ((variant "Writer" (ConPos (TyQual (TyCon "String") "path") (TyCon "Int") (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "List") (TyCon "Bytes")) (TyCon "Int")))))) ())
(DTypeSig true "openReader" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Reader") (TyVar "path"))))))
(DFunDef false "openReader" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EVar "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Reader") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)) (ELit (LInt 0))))))) (EApp (EVar "fileOpenReadRaw") (EVar "path")))))
(DTypeSig true "openWriter" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Writer") (TyVar "path"))))))
(DFunDef false "openWriter" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EVar "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Writer") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EListLit) (ELit (LInt 0))))))) (EApp (EVar "fileOpenWriteRaw") (EVar "path")))))
(DTypeSig true "openAppender" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Writer") (TyVar "path"))))))
(DFunDef false "openAppender" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EVar "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Writer") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EListLit) (ELit (LInt 0))))))) (EApp (EVar "fileOpenAppendRaw") (EVar "path")))))
(DTypeSig true "read" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))
(DFunDef false "read" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "count")) (EIf (EBinOp "<" (EVar "count") (ELit (LInt 0))) (EApp (EVar "Err") (ERecordCreate "FileError" ((fa "kind" (EVar "InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "read count out of range")))))) (EMatch (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 0))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fileError") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "readBuffered") (EVar "path")) (EVar "token")) (EVar "buffer")) (EVar "count"))))))
(DTypeSig false "readBuffered" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int"))) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))))
(DFunDef false "readBuffered" ((PVar "path") (PVar "token") (PVar "buffer") (PVar "count")) (EIf (EBinOp "==" (EVar "count") (ELit (LInt 0))) (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "refillReader") (EVar "path")) (EVar "token")) (EVar "buffer"))) (ELam (PWild) (ELet false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer")) (ELet false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EVar "min") (EVar "count")) (EBinOp "-" (EApp (EVar "B.length") (EVar "available")) (EVar "start")))) (ELet false (PLit LUnit) (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EVar "end"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EVar "end")) (EVar "available"))))))))))
(DTypeSig false "refillReader" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int"))) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool")))))))
(DFunDef false "refillReader" ((PVar "path") (PVar "token") (PVar "buffer")) (EBlock (DoLet false false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer"))) (DoExpr (EIf (EBinOp "<" (EVar "start") (EApp (EVar "B.length") (EVar "available"))) (EApp (EVar "Ok") (EVar "True")) (EMatch (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 8192))) (arm (PCon "Err" (PVar "error")) () (EApp (EVar "Err") (EApp (EApp (EVar "fileError") (EVar "path")) (EVar "error")))) (arm (PCon "Ok" (PVar "raw")) () (EBlock (DoLet false false (PVar "available") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "raw"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (EBinOp ">" (EApp (EVar "B.length") (EVar "available")) (ELit (LInt 0))))))))))))
(DTypeSig true "readUntil" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "U8") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Option") (TyCon "Bytes")))))))
(DFunDef false "readUntil" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "delimiter")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 0))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "refillReader") (EVar "path")) (EVar "token")) (EVar "buffer"))) (ELam ((PVar "ready")) (EIf (EApp (EVar "not") (EVar "ready")) (EApp (EVar "Ok") (EVar "None")) (EBlock (DoLet false false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "B.elemIndexWithin") (EVar "start")) (EApp (EVar "B.length") (EVar "available"))) (EVar "delimiter")) (EVar "available")) (arm (PCon "Some" (PVar "i")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "available"))))))) (arm (PCon "None") () (ELet false (PVar "out") (EApp (EVar "newBuilder") (ELit LUnit)) (ELet false (PVar "remaining") (EIf (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EVar "available") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EApp (EVar "B.length") (EVar "available"))) (EVar "available"))) (ELet false (PLit LUnit) (EApp (EApp (EVar "emitBytes") (EVar "remaining")) (EVar "out")) (ELet false (PLit LUnit) (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EApp (EVar "B.length") (EVar "available")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedSteps") (EApp (EApp (EApp (EApp (EApp (EVar "readUntilStep") (EVar "path")) (EVar "token")) (EVar "buffer")) (EVar "delimiter")) (EVar "out"))) (ELit LUnit))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "buildBytes") (EVar "out"))))))))))))))))))))
(DTypeSig false "readUntilStep" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int"))) (TyFun (TyCon "U8") (TyFun (TyCon "Builder") (TyFun (TyCon "Unit") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyCon "Unit")))))))))))
(DFunDef false "readUntilStep" ((PVar "path") (PVar "token") (PVar "buffer") (PVar "delimiter") (PVar "out") PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "refillReader") (EVar "path")) (EVar "token")) (EVar "buffer"))) (ELam ((PVar "ready")) (EIf (EApp (EVar "not") (EVar "ready")) (EApp (EVar "Ok") (EApp (EVar "Break") (ELit LUnit))) (EBlock (DoLet false false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "B.elemIndexWithin") (EVar "start")) (EApp (EVar "B.length") (EVar "available"))) (EVar "delimiter")) (EVar "available")) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EVar "emitBytes") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "available"))) (EVar "out"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "Break") (ELit LUnit)))))) (arm (PCon "None") () (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EVar "emitBytes") (EVar "available")) (EVar "out"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EApp (EVar "B.length") (EVar "available"))))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "Continue") (ELit LUnit)))))))))))))
(DTypeSig true "readLine" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readLine" ((PAs "reader" (PCon "Reader" (PVar "path") PWild PWild))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readUntil") (EVar "reader")) (ELit (LInt 10)))) (ELam ((PVar "line")) (EMatch (EVar "line") (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "bytes")) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "B.length") (EVar "bytes"))) (DoLet false false (PVar "hasLF") (EBinOp "==" (EApp (EApp (EVar "B.get") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "bytes")) (EApp (EVar "Some") (ELit (LInt 10))))) (DoLet false false (PVar "end") (EIf (EVar "hasLF") (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "n"))) (DoLet false false (PVar "end") (EIf (EBinOp "&&" (EVar "hasLF") (EBinOp "==" (EApp (EApp (EVar "B.get") (EBinOp "-" (EVar "end") (ELit (LInt 1)))) (EVar "bytes")) (EApp (EVar "Some") (ELit (LInt 13))))) (EBinOp "-" (EVar "end") (ELit (LInt 1))) (EVar "end"))) (DoLet false false (PVar "content") (EIf (EBinOp "==" (EVar "end") (EVar "n")) (EVar "bytes") (EApp (EApp (EApp (EVar "B.sliceClamped") (ELit (LInt 0))) (EVar "end")) (EVar "bytes")))) (DoExpr (EMatch (EApp (EVar "B.decodeUtf8") (EVar "content")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "text")))) (arm (PCon "None") () (EApp (EVar "Err") (ERecordCreate "FileError" ((fa "kind" (EVar "InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "line is not valid UTF-8")))))))))))))))
(DTypeSig true "foldLines" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect ((atom "FileRead" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))) (TyFun (TyVar "a") (TyEffect ((atom "FileRead" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))))))
(DFunDef false "foldLines" ((PVar "reader") (PVar "f") (PVar "initial")) (EApp (EApp (EVar "boundedSteps") (EApp (EApp (EVar "foldLinesStep") (EVar "reader")) (EVar "f"))) (EVar "initial")))
(DTypeSig false "foldLinesStep" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect ((atom "FileRead" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))) (TyFun (TyVar "a") (TyEffect ((atom "FileRead" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))))))
(DFunDef false "foldLinesStep" ((PVar "reader") (PVar "f") (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readLine") (EVar "reader"))) (ELam ((PVar "line")) (EMatch (EVar "line") (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "Break") (EVar "acc")))) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "map") (EVar "Continue")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "text"))))))))
(DTypeSig false "boundedSteps" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "boundedSteps" ((PVar "step") (PVar "initial")) (ELetGroup ((lgb "more" (clause ((PVar "acc") (PVar "size")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "boundedChunk") (EVar "step")) (EVar "acc")) (EVar "size"))) (ELam ((PVar "progress")) (EMatch (EVar "progress") (arm (PCon "Break" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))) (arm (PCon "Continue" (PVar "result")) () (EBlock (DoLet false false (PVar "nextSize") (EIf (EBinOp "<" (EVar "size") (ELit (LInt 1073741824))) (EBinOp "*" (EVar "size") (ELit (LInt 2))) (EVar "size"))) (DoExpr (EApp (EApp (EVar "more") (EVar "result")) (EVar "nextSize"))))))))))) (EApp (EApp (EVar "more") (EVar "initial")) (ELit (LInt 16)))))
(DTypeSig false "boundedChunk" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))) (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))))))
(DFunDef false "boundedChunk" ((PVar "step") (PVar "initial") (PVar "size0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "size")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "boundedLeaf") (EVar "step")) (EVar "acc")) (EVar "size")) (ELet false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "left"))) (ELam ((PVar "progress")) (EMatch (EVar "progress") (arm (PCon "Break" (PVar "result")) () (EApp (EVar "Ok") (EApp (EVar "Break") (EVar "result")))) (arm (PCon "Continue" (PVar "result")) () (EApp (EApp (EVar "go") (EVar "result")) (EBinOp "-" (EVar "size") (EVar "left")))))))))))) (EApp (EApp (EVar "go") (EVar "initial")) (EVar "size0"))))
(DTypeSig false "boundedLeaf" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))) (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))))))
(DFunDef false "boundedLeaf" ((PVar "step") (PVar "initial") (PVar "count0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "count")) (EIf (EBinOp "==" (EVar "count") (ELit (LInt 0))) (EApp (EVar "Ok") (EApp (EVar "Continue") (EVar "acc"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "step") (EVar "acc"))) (ELam ((PVar "progress")) (EMatch (EVar "progress") (arm (PCon "Break" (PVar "result")) () (EApp (EVar "Ok") (EApp (EVar "Break") (EVar "result")))) (arm (PCon "Continue" (PVar "result")) () (EApp (EApp (EVar "go") (EVar "result")) (EBinOp "-" (EVar "count") (ELit (LInt 1)))))))))))) (EApp (EApp (EVar "go") (EVar "initial")) (EVar "count0"))))
(DTypeSig true "write" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "write" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") (PVar "buffer"))) (PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeBlock") (EVar "path")) (EVar "token")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (ELet false (PTuple (PVar "parts") (PVar "size")) (EUnOp "!" (EVar "buffer")) (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EBinOp "<=" (EApp (EVar "B.length") (EVar "bytes")) (EBinOp "-" (ELit (LInt 8192)) (EVar "size"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EBinOp "::" (EVar "bytes") (EVar "parts")) (EBinOp "+" (EVar "size") (EApp (EVar "B.length") (EVar "bytes")))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "flush") (EVar "writer"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EIf (EBinOp ">=" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 8192))) (EApp (EApp (EApp (EVar "writeBlock") (EVar "path")) (EVar "token")) (EVar "bytes")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EListLit (EVar "bytes")) (EApp (EVar "B.length") (EVar "bytes"))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))
(DTypeSig false "writeBlock" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))))
(DFunDef false "writeBlock" ((PVar "path") (PVar "token") (PVar "bytes")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EApp (EVar "fileWriteBlockRaw") (EVar "path")) (EVar "token")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes")))))
(DTypeSig true "flush" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "flush" ((PCon "Writer" (PVar "path") (PVar "token") (PVar "buffer"))) (EBlock (DoLet false false (PTuple (PVar "parts") PWild) (EUnOp "!" (EVar "buffer"))) (DoExpr (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EListLit) (ELit (LInt 0)))))) (EApp (EApp (EApp (EVar "writeBlock") (EVar "path")) (EVar "token")) (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "parts"))))))))
(DTypeSig true "seekReader" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "seekReader" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "offset")) (EMatch (EApp (EApp (EApp (EVar "fileSeekReadRaw") (EVar "path")) (EVar "token")) (EVar "offset")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fileError") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "seekWriter" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "seekWriter" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") PWild)) (PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "flush") (EVar "writer"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EApp (EVar "fileSeekWriteRaw") (EVar "path")) (EVar "token")) (EVar "offset"))))))))
(DTypeSig true "closeReader" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "closeReader" ((PCon "Reader" (PVar "path") (PVar "token") PWild)) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EVar "fileCloseReadRaw") (EVar "path")) (EVar "token"))))
(DTypeSig true "closeWriter" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "closeWriter" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") PWild))) (EBlock (DoLet false false (PVar "flushed") (EApp (EVar "flush") (EVar "writer"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EVar "fileCloseWriteRaw") (EVar "path")) (EVar "token")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "flushed")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EVar "closed"))))))))
(DTypeSig true "withReader" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Reader") (TyVar "path")) (TyEffect ((atom "FileRead" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileRead" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withReader" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openReader") (EVar "path"))) (ELam ((PVar "reader")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "reader")) (ELet false (PVar "closed") (EApp (EVar "closeReader") (EVar "reader")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
(DTypeSig true "withWriter" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Writer") (TyVar "path")) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withWriter" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openWriter") (EVar "path"))) (ELam ((PVar "writer")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "writer")) (ELet false (PVar "closed") (EApp (EVar "closeWriter") (EVar "writer")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
(DTypeSig true "withAppender" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Writer") (TyVar "path")) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withAppender" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openAppender") (EVar "path"))) (ELam ((PVar "writer")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "writer")) (ELet false (PVar "closed") (EApp (EVar "closeWriter") (EVar "writer")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
(DTypeSig true "sameContent" (TyFun (TyNamed "a" (TyCon "String")) (TyFun (TyNamed "b" (TyCon "String")) (TyEffect ((atom "FileRead" (name "a")) (atom "FileRead" (name "b"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool"))))))
(DFunDef false "sameContent" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "regularFileSize") (EVar "a"))) (ELam ((PVar "sizeA")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "regularFileSize") (EVar "b"))) (ELam ((PVar "sizeB")) (EIf (EApp (EApp (EVar "sizesDiffer") (EVar "sizeA")) (EVar "sizeB")) (EApp (EVar "Ok") (EVar "False")) (EApp (EApp (EVar "readBoth") (EVar "a")) (EVar "b"))))))))
(DTypeSig false "regularFileSize" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "regularFileSize" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PTuple (PVar "size") (PVar "isDir") (PVar "isFile") PWild)) () (EIf (EVar "isDir") (EApp (EVar "Err") (EApp (EApp (EVar "wrongKind") (EVar "path")) (ELit (LString "Is a directory")))) (EIf (EVar "isFile") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "size"))) (EApp (EVar "Err") (EApp (EApp (EVar "wrongKind") (EVar "path")) (ELit (LString "Not a regular file")))))))))
(DTypeSig false "wrongKind" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "FileError"))))
(DFunDef false "wrongKind" ((PVar "path") (PVar "what")) (ERecordCreate "FileError" ((fa "kind" (EVar "WrongKind")) (fa "path" (EVar "path")) (fa "message" (EVar "what")))))
(DTypeSig false "sizesDiffer" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "sizesDiffer" ((PCon "Some" (PVar "x")) (PCon "Some" (PVar "y"))) (EBinOp "/=" (EVar "x") (EVar "y")))
(DFunDef false "sizesDiffer" (PWild PWild) (EVar "False"))
(DTypeSig false "readBoth" (TyFun (TyNamed "a" (TyCon "String")) (TyFun (TyNamed "b" (TyCon "String")) (TyEffect ((atom "FileRead" (name "a")) (atom "FileRead" (name "b"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool"))))))
(DFunDef false "readBoth" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withReader") (EVar "a")) (ELam ((PVar "ra")) (EApp (EVar "Ok") (EApp (EApp (EVar "readSecond") (EVar "b")) (EVar "ra")))))) (ELam ((PVar "verdict")) (EVar "verdict"))))
(DTypeSig false "readSecond" (TyFun (TyNamed "b" (TyCon "String")) (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyEffect ((atom "FileRead" (name "p")) (atom "FileRead" (name "b"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool"))))))
(DFunDef false "readSecond" ((PVar "b") (PVar "ra")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withReader") (EVar "b")) (ELam ((PVar "rb")) (EApp (EVar "Ok") (EApp (EApp (EVar "sameBlocks") (EVar "ra")) (EVar "rb")))))) (ELam ((PVar "verdict")) (EVar "verdict"))))
(DTypeSig false "sameBlocks" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyApp (TyCon "Reader") (TyVar "q")) (TyEffect ((atom "FileRead" (name "p")) (atom "FileRead" (name "q"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool"))))))
(DFunDef false "sameBlocks" ((PVar "ra") (PVar "rb")) (ELetGroup ((lgb "go" (clause ((PVar "heldA") (PVar "heldB")) (EMatch (EApp (EApp (EVar "nextBlock") (EVar "ra")) (EVar "heldA")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "blockA")) () (EMatch (EApp (EApp (EVar "nextBlock") (EVar "rb")) (EVar "heldB")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "blockB")) () (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "min") (EApp (EVar "B.length") (EVar "blockA"))) (EApp (EVar "B.length") (EVar "blockB")))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (EBinOp "==" (EApp (EVar "B.length") (EVar "blockA")) (EApp (EVar "B.length") (EVar "blockB")))) (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "B.sliceClamped") (ELit (LInt 0))) (EVar "n")) (EVar "blockA")) (EApp (EApp (EApp (EVar "B.sliceClamped") (ELit (LInt 0))) (EVar "n")) (EVar "blockB"))) (EApp (EVar "Ok") (EVar "False")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "n")) (EApp (EVar "B.length") (EVar "blockA"))) (EVar "blockA"))) (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "n")) (EApp (EVar "B.length") (EVar "blockB"))) (EVar "blockB")))))))))))))) (EApp (EApp (EVar "go") (EVar "empty")) (EVar "empty"))))
(DTypeSig false "nextBlock" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Bytes") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))
(DFunDef false "nextBlock" ((PVar "reader") (PVar "held")) (EIf (EBinOp ">" (EApp (EVar "B.length") (EVar "held")) (ELit (LInt 0))) (EApp (EVar "Ok") (EVar "held")) (EApp (EApp (EVar "read") (EVar "reader")) (ELit (LInt 65536)))))
(DTypeSig true "readBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes")))))
(DFunDef false "readBytes" ((PVar "path")) (EApp (EApp (EVar "withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "readToEnd") (EVar "reader")) (EListLit)))))
(DTypeSig false "readToEnd" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))
(DFunDef false "readToEnd" ((PVar "reader") (PVar "blocks")) (EMatch (EApp (EApp (EVar "read") (EVar "reader")) (ELit (LInt 65536))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "block")) () (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "block")) (ELit (LInt 0))) (EApp (EVar "Ok") (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "blocks")))) (EApp (EApp (EVar "readToEnd") (EVar "reader")) (EBinOp "::" (EVar "block") (EVar "blocks")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytebuilder") ((mem "Builder" false) (mem "buildBytes" false) (mem "emitBytes" false) (mem "newBuilder" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "FileErrorKind" () ((variant "NotFound" (ConPos)) (variant "PermissionDenied" (ConPos)) (variant "AlreadyExists" (ConPos)) (variant "InvalidInput" (ConPos)) (variant "WrongKind" (ConPos)) (variant "Closed" (ConPos)) (variant "Other" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FileErrorKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple (PCon "PermissionDenied") (PCon "PermissionDenied")) () (EVar "True")) (arm (PTuple (PCon "AlreadyExists") (PCon "AlreadyExists")) () (EVar "True")) (arm (PTuple (PCon "InvalidInput") (PCon "InvalidInput")) () (EVar "True")) (arm (PTuple (PCon "WrongKind") (PCon "WrongKind")) () (EVar "True")) (arm (PTuple (PCon "Closed") (PCon "Closed")) () (EVar "True")) (arm (PTuple (PCon "Other") (PCon "Other")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FileErrorKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NotFound") () (ELit (LString "NotFound"))) (arm (PCon "PermissionDenied") () (ELit (LString "PermissionDenied"))) (arm (PCon "AlreadyExists") () (ELit (LString "AlreadyExists"))) (arm (PCon "InvalidInput") () (ELit (LString "InvalidInput"))) (arm (PCon "WrongKind") () (ELit (LString "WrongKind"))) (arm (PCon "Closed") () (ELit (LString "Closed"))) (arm (PCon "Other") () (ELit (LString "Other")))))))
(DData Public "FileError" () ((variant "FileError" (ConNamed (field "kind" (TyCon "FileErrorKind")) (field "path" (TyCon "String")) (field "message" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "FileError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FileError" ((rf "kind" (PVar "$der$a0")) (rf "path" (PVar "$der$a1")) (rf "message" (PVar "$der$a2"))) false) (PRec "FileError" ((rf "kind" (PVar "$der$b0")) (rf "path" (PVar "$der$b1")) (rf "message" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "FileError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FileError" ((rf "kind" (PVar "$der$a0")) (rf "path" (PVar "$der$a1")) (rf "message" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FileError {")) (ELit (LString " kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", path = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", message = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DImpl true "Display" ((TyCon "FileError")) () ((im "display" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "message"))) (ELit (LString ""))))))
(DTypeSig false "errorKind" (TyFun (TyCon "Int") (TyCon "FileErrorKind")))
(DFunDef false "errorKind" ((PLit (LInt 1))) (EVar "NotFound"))
(DFunDef false "errorKind" ((PLit (LInt 2))) (EVar "PermissionDenied"))
(DFunDef false "errorKind" ((PLit (LInt 3))) (EVar "AlreadyExists"))
(DFunDef false "errorKind" ((PLit (LInt 4))) (EVar "InvalidInput"))
(DFunDef false "errorKind" ((PLit (LInt 5))) (EVar "WrongKind"))
(DFunDef false "errorKind" ((PLit (LInt 6))) (EVar "Closed"))
(DFunDef false "errorKind" (PWild) (EVar "Other"))
(DTypeSig false "fileError" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "FileError"))))
(DFunDef false "fileError" ((PVar "path") (PTuple (PVar "kind") (PVar "message"))) (ERecordCreate "FileError" ((fa "kind" (EApp (EVar "errorKind") (EVar "kind"))) (fa "path" (EVar "path")) (fa "message" (EVar "message")))))
(DData Abstract "Reader" ("path") ((variant "Reader" (ConPos (TyQual (TyCon "String") "path") (TyCon "Int") (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int")))))) ())
(DData Abstract "Writer" ("path") ((variant "Writer" (ConPos (TyQual (TyCon "String") "path") (TyCon "Int") (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "List") (TyCon "Bytes")) (TyCon "Int")))))) ())
(DTypeSig true "openReader" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Reader") (TyVar "path"))))))
(DFunDef false "openReader" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Reader") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)) (ELit (LInt 0))))))) (EApp (EVar "fileOpenReadRaw") (EVar "path")))))
(DTypeSig true "openWriter" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Writer") (TyVar "path"))))))
(DFunDef false "openWriter" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Writer") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EListLit) (ELit (LInt 0))))))) (EApp (EVar "fileOpenWriteRaw") (EVar "path")))))
(DTypeSig true "openAppender" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Writer") (TyVar "path"))))))
(DFunDef false "openAppender" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Writer") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EListLit) (ELit (LInt 0))))))) (EApp (EVar "fileOpenAppendRaw") (EVar "path")))))
(DTypeSig true "read" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))
(DFunDef false "read" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "count")) (EIf (EBinOp "<" (EDictApp "count") (ELit (LInt 0))) (EApp (EVar "Err") (ERecordCreate "FileError" ((fa "kind" (EVar "InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "read count out of range")))))) (EMatch (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 0))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fileError") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "readBuffered") (EVar "path")) (EVar "token")) (EVar "buffer")) (EDictApp "count"))))))
(DTypeSig false "readBuffered" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int"))) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))))
(DFunDef false "readBuffered" ((PVar "path") (PVar "token") (PVar "buffer") (PVar "count")) (EIf (EBinOp "==" (EDictApp "count") (ELit (LInt 0))) (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "refillReader") (EVar "path")) (EVar "token")) (EVar "buffer"))) (ELam (PWild) (ELet false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer")) (ELet false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EMethodRef "min") (EDictApp "count")) (EBinOp "-" (EApp (EVar "B.length") (EVar "available")) (EVar "start")))) (ELet false (PLit LUnit) (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EVar "end"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EVar "end")) (EVar "available"))))))))))
(DTypeSig false "refillReader" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int"))) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool")))))))
(DFunDef false "refillReader" ((PVar "path") (PVar "token") (PVar "buffer")) (EBlock (DoLet false false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer"))) (DoExpr (EIf (EBinOp "<" (EVar "start") (EApp (EVar "B.length") (EVar "available"))) (EApp (EVar "Ok") (EVar "True")) (EMatch (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 8192))) (arm (PCon "Err" (PVar "error")) () (EApp (EVar "Err") (EApp (EApp (EVar "fileError") (EVar "path")) (EVar "error")))) (arm (PCon "Ok" (PVar "raw")) () (EBlock (DoLet false false (PVar "available") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "raw"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (EBinOp ">" (EApp (EVar "B.length") (EVar "available")) (ELit (LInt 0))))))))))))
(DTypeSig true "readUntil" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "U8") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Option") (TyCon "Bytes")))))))
(DFunDef false "readUntil" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "delimiter")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 0))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "refillReader") (EVar "path")) (EVar "token")) (EVar "buffer"))) (ELam ((PVar "ready")) (EIf (EApp (EVar "not") (EVar "ready")) (EApp (EVar "Ok") (EVar "None")) (EBlock (DoLet false false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "B.elemIndexWithin") (EVar "start")) (EApp (EVar "B.length") (EVar "available"))) (EVar "delimiter")) (EVar "available")) (arm (PCon "Some" (PVar "i")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "available"))))))) (arm (PCon "None") () (ELet false (PVar "out") (EApp (EVar "newBuilder") (ELit LUnit)) (ELet false (PVar "remaining") (EIf (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EVar "available") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EApp (EVar "B.length") (EVar "available"))) (EVar "available"))) (ELet false (PLit LUnit) (EApp (EApp (EVar "emitBytes") (EVar "remaining")) (EVar "out")) (ELet false (PLit LUnit) (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EApp (EVar "B.length") (EVar "available")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "boundedSteps") (EApp (EApp (EApp (EApp (EApp (EVar "readUntilStep") (EVar "path")) (EVar "token")) (EVar "buffer")) (EVar "delimiter")) (EVar "out"))) (ELit LUnit))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "buildBytes") (EVar "out"))))))))))))))))))))
(DTypeSig false "readUntilStep" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int"))) (TyFun (TyCon "U8") (TyFun (TyCon "Builder") (TyFun (TyCon "Unit") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyCon "Unit")))))))))))
(DFunDef false "readUntilStep" ((PVar "path") (PVar "token") (PVar "buffer") (PVar "delimiter") (PVar "out") PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "refillReader") (EVar "path")) (EVar "token")) (EVar "buffer"))) (ELam ((PVar "ready")) (EIf (EApp (EVar "not") (EVar "ready")) (EApp (EVar "Ok") (EApp (EVar "Break") (ELit LUnit))) (EBlock (DoLet false false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "B.elemIndexWithin") (EVar "start")) (EApp (EVar "B.length") (EVar "available"))) (EVar "delimiter")) (EVar "available")) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EVar "emitBytes") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "available"))) (EVar "out"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "Break") (ELit LUnit)))))) (arm (PCon "None") () (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EVar "emitBytes") (EVar "available")) (EVar "out"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EVar "available") (EApp (EVar "B.length") (EVar "available"))))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "Continue") (ELit LUnit)))))))))))))
(DTypeSig true "readLine" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "readLine" ((PAs "reader" (PCon "Reader" (PVar "path") PWild PWild))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readUntil") (EVar "reader")) (ELit (LInt 10)))) (ELam ((PVar "line")) (EMatch (EVar "line") (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "bytes")) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "B.length") (EVar "bytes"))) (DoLet false false (PVar "hasLF") (EBinOp "==" (EApp (EApp (EVar "B.get") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "bytes")) (EApp (EVar "Some") (ELit (LInt 10))))) (DoLet false false (PVar "end") (EIf (EVar "hasLF") (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "n"))) (DoLet false false (PVar "end") (EIf (EBinOp "&&" (EVar "hasLF") (EBinOp "==" (EApp (EApp (EVar "B.get") (EBinOp "-" (EVar "end") (ELit (LInt 1)))) (EVar "bytes")) (EApp (EVar "Some") (ELit (LInt 13))))) (EBinOp "-" (EVar "end") (ELit (LInt 1))) (EVar "end"))) (DoLet false false (PVar "content") (EIf (EBinOp "==" (EVar "end") (EVar "n")) (EVar "bytes") (EApp (EApp (EApp (EVar "B.sliceClamped") (ELit (LInt 0))) (EVar "end")) (EVar "bytes")))) (DoExpr (EMatch (EApp (EVar "B.decodeUtf8") (EVar "content")) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "text")))) (arm (PCon "None") () (EApp (EVar "Err") (ERecordCreate "FileError" ((fa "kind" (EVar "InvalidInput")) (fa "path" (EVar "path")) (fa "message" (ELit (LString "line is not valid UTF-8")))))))))))))))
(DTypeSig true "foldLines" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect ((atom "FileRead" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))) (TyFun (TyVar "a") (TyEffect ((atom "FileRead" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))))))
(DFunDef false "foldLines" ((PVar "reader") (PVar "f") (PVar "initial")) (EApp (EApp (EVar "boundedSteps") (EApp (EApp (EVar "foldLinesStep") (EVar "reader")) (EVar "f"))) (EVar "initial")))
(DTypeSig false "foldLinesStep" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyFun (TyVar "a") (TyFun (TyCon "String") (TyEffect ((atom "FileRead" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))) (TyFun (TyVar "a") (TyEffect ((atom "FileRead" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))))))
(DFunDef false "foldLinesStep" ((PVar "reader") (PVar "f") (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readLine") (EVar "reader"))) (ELam ((PVar "line")) (EMatch (EVar "line") (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "Break") (EVar "acc")))) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EMethodRef "map") (EVar "Continue")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "text"))))))))
(DTypeSig false "boundedSteps" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "boundedSteps" ((PVar "step") (PVar "initial")) (ELetGroup ((lgb "more" (clause ((PVar "acc") (PVar "size")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "boundedChunk") (EVar "step")) (EVar "acc")) (EVar "size"))) (ELam ((PVar "progress")) (EMatch (EVar "progress") (arm (PCon "Break" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))) (arm (PCon "Continue" (PVar "result")) () (EBlock (DoLet false false (PVar "nextSize") (EIf (EBinOp "<" (EVar "size") (ELit (LInt 1073741824))) (EBinOp "*" (EVar "size") (ELit (LInt 2))) (EVar "size"))) (DoExpr (EApp (EApp (EVar "more") (EVar "result")) (EVar "nextSize"))))))))))) (EApp (EApp (EVar "more") (EVar "initial")) (ELit (LInt 16)))))
(DTypeSig false "boundedChunk" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))) (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))))))
(DFunDef false "boundedChunk" ((PVar "step") (PVar "initial") (PVar "size0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "size")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "boundedLeaf") (EVar "step")) (EVar "acc")) (EVar "size")) (ELet false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "acc")) (EVar "left"))) (ELam ((PVar "progress")) (EMatch (EVar "progress") (arm (PCon "Break" (PVar "result")) () (EApp (EVar "Ok") (EApp (EVar "Break") (EVar "result")))) (arm (PCon "Continue" (PVar "result")) () (EApp (EApp (EVar "go") (EVar "result")) (EBinOp "-" (EVar "size") (EVar "left")))))))))))) (EApp (EApp (EVar "go") (EVar "initial")) (EVar "size0"))))
(DTypeSig false "boundedLeaf" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))) (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "ControlFlow") (TyVar "a"))))))))
(DFunDef false "boundedLeaf" ((PVar "step") (PVar "initial") (PVar "count0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PVar "count")) (EIf (EBinOp "==" (EDictApp "count") (ELit (LInt 0))) (EApp (EVar "Ok") (EApp (EVar "Continue") (EVar "acc"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "step") (EVar "acc"))) (ELam ((PVar "progress")) (EMatch (EVar "progress") (arm (PCon "Break" (PVar "result")) () (EApp (EVar "Ok") (EApp (EVar "Break") (EVar "result")))) (arm (PCon "Continue" (PVar "result")) () (EApp (EApp (EVar "go") (EVar "result")) (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))))))))))) (EApp (EApp (EVar "go") (EVar "initial")) (EVar "count0"))))
(DTypeSig true "write" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "write" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") (PVar "buffer"))) (PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeBlock") (EVar "path")) (EVar "token")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (ELet false (PTuple (PVar "parts") (PVar "size")) (EUnOp "!" (EVar "buffer")) (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EBinOp "<=" (EApp (EVar "B.length") (EVar "bytes")) (EBinOp "-" (ELit (LInt 8192)) (EVar "size"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EBinOp "::" (EVar "bytes") (EVar "parts")) (EBinOp "+" (EVar "size") (EApp (EVar "B.length") (EVar "bytes")))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "flush") (EVar "writer"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EIf (EBinOp ">=" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 8192))) (EApp (EApp (EApp (EVar "writeBlock") (EVar "path")) (EVar "token")) (EVar "bytes")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EListLit (EVar "bytes")) (EApp (EVar "B.length") (EVar "bytes"))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))
(DTypeSig false "writeBlock" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))))
(DFunDef false "writeBlock" ((PVar "path") (PVar "token") (PVar "bytes")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EApp (EVar "fileWriteBlockRaw") (EVar "path")) (EVar "token")) (EApp (EVar "B.lendByteBlockUnsafe") (EVar "bytes")))))
(DTypeSig true "flush" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "flush" ((PCon "Writer" (PVar "path") (PVar "token") (PVar "buffer"))) (EBlock (DoLet false false (PTuple (PVar "parts") PWild) (EUnOp "!" (EVar "buffer"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EListLit) (ELit (LInt 0)))))) (EApp (EApp (EApp (EVar "writeBlock") (EVar "path")) (EVar "token")) (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "parts"))))))))
(DTypeSig true "seekReader" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "seekReader" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "offset")) (EMatch (EApp (EApp (EApp (EVar "fileSeekReadRaw") (EVar "path")) (EVar "token")) (EVar "offset")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fileError") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buffer")) (ETuple (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "seekWriter" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "seekWriter" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") PWild)) (PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "flush") (EVar "writer"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EApp (EVar "fileSeekWriteRaw") (EVar "path")) (EVar "token")) (EVar "offset"))))))))
(DTypeSig true "closeReader" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "closeReader" ((PCon "Reader" (PVar "path") (PVar "token") PWild)) (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EVar "fileCloseReadRaw") (EVar "path")) (EVar "token"))))
(DTypeSig true "closeWriter" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "closeWriter" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") PWild))) (EBlock (DoLet false false (PVar "flushed") (EApp (EVar "flush") (EVar "writer"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "mapErr") (EApp (EVar "fileError") (EVar "path"))) (EApp (EApp (EVar "fileCloseWriteRaw") (EVar "path")) (EVar "token")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "flushed")) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EVar "closed"))))))))
(DTypeSig true "withReader" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Reader") (TyVar "path")) (TyEffect ((atom "FileRead" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileRead" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withReader" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openReader") (EVar "path"))) (ELam ((PVar "reader")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "reader")) (ELet false (PVar "closed") (EApp (EVar "closeReader") (EVar "reader")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
(DTypeSig true "withWriter" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Writer") (TyVar "path")) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withWriter" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openWriter") (EVar "path"))) (ELam ((PVar "writer")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "writer")) (ELet false (PVar "closed") (EApp (EVar "closeWriter") (EVar "writer")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
(DTypeSig true "withAppender" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Writer") (TyVar "path")) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withAppender" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openAppender") (EVar "path"))) (ELam ((PVar "writer")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "writer")) (ELet false (PVar "closed") (EApp (EVar "closeWriter") (EVar "writer")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
(DTypeSig true "sameContent" (TyFun (TyNamed "a" (TyCon "String")) (TyFun (TyNamed "b" (TyCon "String")) (TyEffect ((atom "FileRead" (name "a")) (atom "FileRead" (name "b"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool"))))))
(DFunDef false "sameContent" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "regularFileSize") (EVar "a"))) (ELam ((PVar "sizeA")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "regularFileSize") (EVar "b"))) (ELam ((PVar "sizeB")) (EIf (EApp (EApp (EVar "sizesDiffer") (EVar "sizeA")) (EVar "sizeB")) (EApp (EVar "Ok") (EVar "False")) (EApp (EApp (EVar "readBoth") (EVar "a")) (EVar "b"))))))))
(DTypeSig false "regularFileSize" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "regularFileSize" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Ok" (PTuple (PVar "size") (PVar "isDir") (PVar "isFile") PWild)) () (EIf (EVar "isDir") (EApp (EVar "Err") (EApp (EApp (EVar "wrongKind") (EVar "path")) (ELit (LString "Is a directory")))) (EIf (EVar "isFile") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "size"))) (EApp (EVar "Err") (EApp (EApp (EVar "wrongKind") (EVar "path")) (ELit (LString "Not a regular file")))))))))
(DTypeSig false "wrongKind" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "FileError"))))
(DFunDef false "wrongKind" ((PVar "path") (PVar "what")) (ERecordCreate "FileError" ((fa "kind" (EVar "WrongKind")) (fa "path" (EVar "path")) (fa "message" (EVar "what")))))
(DTypeSig false "sizesDiffer" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "sizesDiffer" ((PCon "Some" (PVar "x")) (PCon "Some" (PVar "y"))) (EBinOp "/=" (EVar "x") (EVar "y")))
(DFunDef false "sizesDiffer" (PWild PWild) (EVar "False"))
(DTypeSig false "readBoth" (TyFun (TyNamed "a" (TyCon "String")) (TyFun (TyNamed "b" (TyCon "String")) (TyEffect ((atom "FileRead" (name "a")) (atom "FileRead" (name "b"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool"))))))
(DFunDef false "readBoth" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withReader") (EVar "a")) (ELam ((PVar "ra")) (EApp (EVar "Ok") (EApp (EApp (EVar "readSecond") (EVar "b")) (EVar "ra")))))) (ELam ((PVar "verdict")) (EVar "verdict"))))
(DTypeSig false "readSecond" (TyFun (TyNamed "b" (TyCon "String")) (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyEffect ((atom "FileRead" (name "p")) (atom "FileRead" (name "b"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool"))))))
(DFunDef false "readSecond" ((PVar "b") (PVar "ra")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "withReader") (EVar "b")) (ELam ((PVar "rb")) (EApp (EVar "Ok") (EApp (EApp (EVar "sameBlocks") (EVar "ra")) (EVar "rb")))))) (ELam ((PVar "verdict")) (EVar "verdict"))))
(DTypeSig false "sameBlocks" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyApp (TyCon "Reader") (TyVar "q")) (TyEffect ((atom "FileRead" (name "p")) (atom "FileRead" (name "q"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bool"))))))
(DFunDef false "sameBlocks" ((PVar "ra") (PVar "rb")) (ELetGroup ((lgb "go" (clause ((PVar "heldA") (PVar "heldB")) (EMatch (EApp (EApp (EVar "nextBlock") (EVar "ra")) (EVar "heldA")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "blockA")) () (EMatch (EApp (EApp (EVar "nextBlock") (EVar "rb")) (EVar "heldB")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "blockB")) () (EBlock (DoLet false false (PVar "n") (EApp (EApp (EMethodRef "min") (EApp (EVar "B.length") (EVar "blockA"))) (EApp (EVar "B.length") (EVar "blockB")))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (EBinOp "==" (EApp (EVar "B.length") (EVar "blockA")) (EApp (EVar "B.length") (EVar "blockB")))) (EIf (EBinOp "/=" (EApp (EApp (EApp (EVar "B.sliceClamped") (ELit (LInt 0))) (EVar "n")) (EVar "blockA")) (EApp (EApp (EApp (EVar "B.sliceClamped") (ELit (LInt 0))) (EVar "n")) (EVar "blockB"))) (EApp (EVar "Ok") (EVar "False")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "n")) (EApp (EVar "B.length") (EVar "blockA"))) (EVar "blockA"))) (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "n")) (EApp (EVar "B.length") (EVar "blockB"))) (EVar "blockB")))))))))))))) (EApp (EApp (EVar "go") (EMethodRef "empty")) (EMethodRef "empty"))))
(DTypeSig false "nextBlock" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Bytes") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))
(DFunDef false "nextBlock" ((PVar "reader") (PVar "held")) (EIf (EBinOp ">" (EApp (EVar "B.length") (EVar "held")) (ELit (LInt 0))) (EApp (EVar "Ok") (EVar "held")) (EApp (EApp (EVar "read") (EVar "reader")) (ELit (LInt 65536)))))
(DTypeSig true "readBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes")))))
(DFunDef false "readBytes" ((PVar "path")) (EApp (EApp (EVar "withReader") (EVar "path")) (ELam ((PVar "reader")) (EApp (EApp (EVar "readToEnd") (EVar "reader")) (EListLit)))))
(DTypeSig false "readToEnd" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))
(DFunDef false "readToEnd" ((PVar "reader") (PVar "blocks")) (EMatch (EApp (EApp (EVar "read") (EVar "reader")) (ELit (LInt 65536))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "block")) () (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "block")) (ELit (LInt 0))) (EApp (EVar "Ok") (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "blocks")))) (EApp (EApp (EVar "readToEnd") (EVar "reader")) (EBinOp "::" (EVar "block") (EVar "blocks")))))))
