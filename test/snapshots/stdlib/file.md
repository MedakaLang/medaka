# META
source_lines=235
stages=DESUGAR,MARK
# SOURCE
{- | Scoped binary file access with explicit read and write failures.

   A reader or writer stays open until closed. `withReader` and `withWriter`
   close it after the callback returns, including when the callback returns an
   error. Every read, write and seek checks the current authority for its path.
   Each handle has one logical owner. Callers sharing a handle across threads
   must serialize its operations, including close.
   For example, a program can read the first block of a file with

   ```medaka
   import file as F
   import bytes as B
   import bytes.{Bytes}
   import io.{eprintln}

   firstBlock : (path : String) -> <FileRead path> Result F.FileError Bytes
   firstBlock path = F.withReader path (reader => F.read reader 4096)

   main = match firstBlock "input.bin"
     Ok block => println (B.length block)
     Err error => eprintln error.message
   ```

   A writer can call `write` repeatedly and use `flush` to report a buffered
   write failure before closing. Both scoped operations report a close failure
   when the callback succeeded. `FileError.kind` gives a portable category and
   `FileError.message` carries the host's detail.

   Stream operations run in native programs, native tests, and `medaka run`
   with the eval engine. The VM and Wasm targets do not currently provide
   stream handles. Wasm target checking rejects programs that reach them.
   -}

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

-- | A file error with a portable category and the host's diagnostic.
public export data FileError = FileError {
  kind : FileErrorKind,
  message : String,
} deriving (Eq, Debug)

errorKind : Int -> FileErrorKind
errorKind 1 = NotFound
errorKind 2 = PermissionDenied
errorKind 3 = AlreadyExists
errorKind 4 = InvalidInput
errorKind 5 = WrongKind
errorKind 6 = Closed
errorKind _ = Other

fileError : (Int, String) -> FileError
fileError (kind, message) =
  FileError { kind = errorKind kind, message = message }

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
    fileError
    (map
      (token => Reader path token (Ref (B.fromArrayAssumeByteDomain [||], 0)))
      (fileOpenReadRaw path))

-- | Opens a file for writing, creating it if needed and truncating its contents.
export
openWriter : (path : String) -> <FileWrite path> Result FileError (Writer path)
openWriter path =
  mapErr
    fileError
    (map (token => Writer path token (Ref ([], 0))) (fileOpenWriteRaw path))

{- | Reads up to `count` bytes. A read may return fewer bytes than requested.
   An empty result means end of file when `count` is positive. A zero count
   returns empty bytes, and a negative count is an error. -}
export
read : Reader p -> Int -> <FileRead p> Result FileError Bytes
read (Reader path token buffer) count =
  if count < 0 then
    Err FileError { kind = InvalidInput, message = "read count out of range" }
  else match fileReadRaw path token 0
    Err e => Err (fileError e)
    Ok _ => readBuffered path token buffer count

readBuffered : (path : String) ->
  Int ->
  Ref (Bytes, Int) ->
  Int ->
  <FileRead path> Result FileError Bytes
readBuffered path token buffer count =
  let (available, start) = !buffer
  if count == 0 then
    Ok (B.fromArrayAssumeByteDomain [||])
  else if start < B.length available then
    let end = start + min count (B.length available - start)
    buffer := (available, end)
    Ok (B.sliceClamped start end available)
  else match fileReadRaw path token 8192
    Err e => Err (fileError e)
    Ok raw =>
      let available = B.fromArrayAssumeByteDomain raw
      buffer := (available, min count (B.length available))
      Ok (B.take count available)

{- | Buffers bytes to write, flushing when the buffer fills.
   Call `flush` or `closeWriter` to report a deferred write failure. A failure
   can occur after part of the input was written. After a host write failure
   the writer refuses further writes and seeks, and can still be closed. -}
export
write : Writer p -> Bytes -> <FileWrite p> Result FileError Unit
write (writer@(Writer path token buffer)) bytes = do
  () <- mapErr fileError (fileWriteRaw path token [||])
  let (parts, size) = !buffer
  if B.length bytes == 0 then
    Ok ()
  else if B.length bytes <= 8192 - size then
    buffer := (bytes :: parts, size + B.length bytes)
    Ok ()
  else do
    () <- flush writer
    if B.length bytes >= 8192 then
      writeChunks path token bytes
    else
      buffer := ([bytes], B.length bytes)
      Ok ()

writeChunks : (path : String) ->
  Int ->
  Bytes ->
  <FileWrite path> Result FileError Unit
writeChunks path token bytes = go 0 (1 + (B.length bytes - 1) / 8192)
  where
    go lo hi =
      if hi - lo == 1 then
        let start = lo * 8192
        let end = start + min 8192 (B.length bytes - start)
        mapErr
          fileError
          (fileWriteRaw path token (B.toArray (B.sliceClamped start end bytes)))
      else do
        let mid = lo + (hi - lo) / 2
        () <- go lo mid
        go mid hi

-- | Writes buffered bytes to the file, reporting any failure. Does not call `fsync`.
export
flush : Writer p -> <FileWrite p> Result FileError Unit
flush (Writer path token buffer) =
  let (parts, _) = !buffer
  match fileWriteRaw path token (B.toArray (B.concat (reverse parts)))
    Err e => Err (fileError e)
    Ok _ =>
      buffer := ([], 0)
      Ok ()

-- | Moves the reader to an absolute byte offset from the start of the file.
export
seekReader : Reader p -> Int -> <FileRead p> Result FileError Unit
seekReader (Reader path token buffer) offset =
  match fileSeekReadRaw path token offset
    Err e => Err (fileError e)
    Ok _ =>
      buffer := (B.fromArrayAssumeByteDomain [||], 0)
      Ok ()

{- | Flushes pending bytes, then moves the writer to an absolute byte offset
   from the start of the file. -}
export
seekWriter : Writer p -> Int -> <FileWrite p> Result FileError Unit
seekWriter (writer@(Writer path token _)) offset = do
  () <- flush writer
  mapErr fileError (fileSeekWriteRaw path token offset)

-- | Closes the reader, reporting a close failure.
export
closeReader : Reader p -> <FileRead p> Result FileError Unit
closeReader (Reader path token _) =
  mapErr fileError (fileCloseReadRaw path token)

-- | Closes the writer, reporting a close failure.
export
closeWriter : Writer p -> <FileWrite p> Result FileError Unit
closeWriter (writer@(Writer path token _)) =
  let flushed = flush writer
  let closed = mapErr fileError (fileCloseWriteRaw path token)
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "FileErrorKind" () ((variant "NotFound" (ConPos)) (variant "PermissionDenied" (ConPos)) (variant "AlreadyExists" (ConPos)) (variant "InvalidInput" (ConPos)) (variant "WrongKind" (ConPos)) (variant "Closed" (ConPos)) (variant "Other" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FileErrorKind")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple (PCon "PermissionDenied") (PCon "PermissionDenied")) () (EVar "True")) (arm (PTuple (PCon "AlreadyExists") (PCon "AlreadyExists")) () (EVar "True")) (arm (PTuple (PCon "InvalidInput") (PCon "InvalidInput")) () (EVar "True")) (arm (PTuple (PCon "WrongKind") (PCon "WrongKind")) () (EVar "True")) (arm (PTuple (PCon "Closed") (PCon "Closed")) () (EVar "True")) (arm (PTuple (PCon "Other") (PCon "Other")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FileErrorKind")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "NotFound") () (ELit (LString "NotFound"))) (arm (PCon "PermissionDenied") () (ELit (LString "PermissionDenied"))) (arm (PCon "AlreadyExists") () (ELit (LString "AlreadyExists"))) (arm (PCon "InvalidInput") () (ELit (LString "InvalidInput"))) (arm (PCon "WrongKind") () (ELit (LString "WrongKind"))) (arm (PCon "Closed") () (ELit (LString "Closed"))) (arm (PCon "Other") () (ELit (LString "Other")))))))
(DData Public "FileError" () ((variant "FileError" (ConNamed (field "kind" (TyCon "FileErrorKind")) (field "message" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "FileError")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "FileError" ((rf "kind" (PVar "__a0")) (rf "message" (PVar "__a1"))) false) (PRec "FileError" ((rf "kind" (PVar "__b0")) (rf "message" (PVar "__b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "FileError")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "FileError" ((rf "kind" (PVar "__a0")) (rf "message" (PVar "__a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FileError {")) (ELit (LString " kind = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", message = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString " }"))))))))
(DTypeSig false "errorKind" (TyFun (TyCon "Int") (TyCon "FileErrorKind")))
(DFunDef false "errorKind" ((PLit (LInt 1))) (EVar "NotFound"))
(DFunDef false "errorKind" ((PLit (LInt 2))) (EVar "PermissionDenied"))
(DFunDef false "errorKind" ((PLit (LInt 3))) (EVar "AlreadyExists"))
(DFunDef false "errorKind" ((PLit (LInt 4))) (EVar "InvalidInput"))
(DFunDef false "errorKind" ((PLit (LInt 5))) (EVar "WrongKind"))
(DFunDef false "errorKind" ((PLit (LInt 6))) (EVar "Closed"))
(DFunDef false "errorKind" (PWild) (EVar "Other"))
(DTypeSig false "fileError" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "FileError")))
(DFunDef false "fileError" ((PTuple (PVar "kind") (PVar "message"))) (ERecordCreate "FileError" ((fa "kind" (EApp (EVar "errorKind") (EVar "kind"))) (fa "message" (EVar "message")))))
(DData Abstract "Reader" ("path") ((variant "Reader" (ConPos (TyQual (TyCon "String") "path") (TyCon "Int") (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int")))))) ())
(DData Abstract "Writer" ("path") ((variant "Writer" (ConPos (TyQual (TyCon "String") "path") (TyCon "Int") (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "List") (TyCon "Bytes")) (TyCon "Int")))))) ())
(DTypeSig true "openReader" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Reader") (TyVar "path"))))))
(DFunDef false "openReader" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EVar "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Reader") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)) (ELit (LInt 0))))))) (EApp (EVar "fileOpenReadRaw") (EVar "path")))))
(DTypeSig true "openWriter" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Writer") (TyVar "path"))))))
(DFunDef false "openWriter" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EVar "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Writer") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EListLit) (ELit (LInt 0))))))) (EApp (EVar "fileOpenWriteRaw") (EVar "path")))))
(DTypeSig true "read" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))
(DFunDef false "read" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "count")) (EIf (EBinOp "<" (EVar "count") (ELit (LInt 0))) (EApp (EVar "Err") (ERecordCreate "FileError" ((fa "kind" (EVar "InvalidInput")) (fa "message" (ELit (LString "read count out of range")))))) (EMatch (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 0))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "fileError") (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "readBuffered") (EVar "path")) (EVar "token")) (EVar "buffer")) (EVar "count"))))))
(DTypeSig false "readBuffered" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int"))) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))))
(DFunDef false "readBuffered" ((PVar "path") (PVar "token") (PVar "buffer") (PVar "count")) (EBlock (DoLet false false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer"))) (DoExpr (EIf (EBinOp "==" (EVar "count") (ELit (LInt 0))) (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit))) (EIf (EBinOp "<" (EVar "start") (EApp (EVar "B.length") (EVar "available"))) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EVar "min") (EVar "count")) (EBinOp "-" (EApp (EVar "B.length") (EVar "available")) (EVar "start"))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EVar "available") (EVar "end")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EVar "end")) (EVar "available"))))) (EMatch (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 8192))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "fileError") (EVar "e")))) (arm (PCon "Ok" (PVar "raw")) () (EBlock (DoLet false false (PVar "available") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "raw"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EVar "available") (EApp (EApp (EVar "min") (EVar "count")) (EApp (EVar "B.length") (EVar "available")))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "B.take") (EVar "count")) (EVar "available"))))))))))))
(DTypeSig true "write" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "write" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") (PVar "buffer"))) (PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EApp (EVar "fileWriteRaw") (EVar "path")) (EVar "token")) (EArrayLit)))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (ELet false (PTuple (PVar "parts") (PVar "size")) (EUnOp "!" (EVar "buffer")) (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EBinOp "<=" (EApp (EVar "B.length") (EVar "bytes")) (EBinOp "-" (ELit (LInt 8192)) (EVar "size"))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EBinOp "::" (EVar "bytes") (EVar "parts")) (EBinOp "+" (EVar "size") (EApp (EVar "B.length") (EVar "bytes")))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "flush") (EVar "writer"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EIf (EBinOp ">=" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 8192))) (EApp (EApp (EApp (EVar "writeChunks") (EVar "path")) (EVar "token")) (EVar "bytes")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EListLit (EVar "bytes")) (EApp (EVar "B.length") (EVar "bytes"))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))
(DTypeSig false "writeChunks" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))))
(DFunDef false "writeChunks" ((PVar "path") (PVar "token") (PVar "bytes")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp "==" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "start") (EBinOp "*" (EVar "lo") (ELit (LInt 8192)))) (DoLet false false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EVar "min") (ELit (LInt 8192))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "start"))))) (DoExpr (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EApp (EVar "fileWriteRaw") (EVar "path")) (EVar "token")) (EApp (EVar "B.toArray") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EVar "end")) (EVar "bytes"))))))) (ELet false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi"))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "+" (ELit (LInt 1)) (EBinOp "/" (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 1))) (ELit (LInt 8192)))))))
(DTypeSig true "flush" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "flush" ((PCon "Writer" (PVar "path") (PVar "token") (PVar "buffer"))) (EBlock (DoLet false false (PTuple (PVar "parts") PWild) (EUnOp "!" (EVar "buffer"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "fileWriteRaw") (EVar "path")) (EVar "token")) (EApp (EVar "B.toArray") (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "parts"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "fileError") (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EListLit) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))
(DTypeSig true "seekReader" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "seekReader" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "offset")) (EMatch (EApp (EApp (EApp (EVar "fileSeekReadRaw") (EVar "path")) (EVar "token")) (EVar "offset")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "fileError") (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "seekWriter" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "seekWriter" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") PWild)) (PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "flush") (EVar "writer"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EApp (EVar "fileSeekWriteRaw") (EVar "path")) (EVar "token")) (EVar "offset"))))))))
(DTypeSig true "closeReader" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "closeReader" ((PCon "Reader" (PVar "path") (PVar "token") PWild)) (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EVar "fileCloseReadRaw") (EVar "path")) (EVar "token"))))
(DTypeSig true "closeWriter" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "closeWriter" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") PWild))) (EBlock (DoLet false false (PVar "flushed") (EApp (EVar "flush") (EVar "writer"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EVar "fileCloseWriteRaw") (EVar "path")) (EVar "token")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "flushed")) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EVar "closed"))))))))
(DTypeSig true "withReader" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Reader") (TyVar "path")) (TyEffect ((atom "FileRead" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileRead" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withReader" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openReader") (EVar "path"))) (ELam ((PVar "reader")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "reader")) (ELet false (PVar "closed") (EApp (EVar "closeReader") (EVar "reader")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
(DTypeSig true "withWriter" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Writer") (TyVar "path")) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withWriter" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openWriter") (EVar "path"))) (ELam ((PVar "writer")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "writer")) (ELet false (PVar "closed") (EApp (EVar "closeWriter") (EVar "writer")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "FileErrorKind" () ((variant "NotFound" (ConPos)) (variant "PermissionDenied" (ConPos)) (variant "AlreadyExists" (ConPos)) (variant "InvalidInput" (ConPos)) (variant "WrongKind" (ConPos)) (variant "Closed" (ConPos)) (variant "Other" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FileErrorKind")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple (PCon "PermissionDenied") (PCon "PermissionDenied")) () (EVar "True")) (arm (PTuple (PCon "AlreadyExists") (PCon "AlreadyExists")) () (EVar "True")) (arm (PTuple (PCon "InvalidInput") (PCon "InvalidInput")) () (EVar "True")) (arm (PTuple (PCon "WrongKind") (PCon "WrongKind")) () (EVar "True")) (arm (PTuple (PCon "Closed") (PCon "Closed")) () (EVar "True")) (arm (PTuple (PCon "Other") (PCon "Other")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FileErrorKind")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "NotFound") () (ELit (LString "NotFound"))) (arm (PCon "PermissionDenied") () (ELit (LString "PermissionDenied"))) (arm (PCon "AlreadyExists") () (ELit (LString "AlreadyExists"))) (arm (PCon "InvalidInput") () (ELit (LString "InvalidInput"))) (arm (PCon "WrongKind") () (ELit (LString "WrongKind"))) (arm (PCon "Closed") () (ELit (LString "Closed"))) (arm (PCon "Other") () (ELit (LString "Other")))))))
(DData Public "FileError" () ((variant "FileError" (ConNamed (field "kind" (TyCon "FileErrorKind")) (field "message" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "FileError")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PRec "FileError" ((rf "kind" (PVar "__a0")) (rf "message" (PVar "__a1"))) false) (PRec "FileError" ((rf "kind" (PVar "__b0")) (rf "message" (PVar "__b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "FileError")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PRec "FileError" ((rf "kind" (PVar "__a0")) (rf "message" (PVar "__a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FileError {")) (ELit (LString " kind = "))) (EApp (EVar "$core.debug") (EVar "__a0"))) (ELit (LString ", message = "))) (EApp (EVar "$core.debug") (EVar "__a1"))) (ELit (LString " }"))))))))
(DTypeSig false "errorKind" (TyFun (TyCon "Int") (TyCon "FileErrorKind")))
(DFunDef false "errorKind" ((PLit (LInt 1))) (EVar "NotFound"))
(DFunDef false "errorKind" ((PLit (LInt 2))) (EVar "PermissionDenied"))
(DFunDef false "errorKind" ((PLit (LInt 3))) (EVar "AlreadyExists"))
(DFunDef false "errorKind" ((PLit (LInt 4))) (EVar "InvalidInput"))
(DFunDef false "errorKind" ((PLit (LInt 5))) (EVar "WrongKind"))
(DFunDef false "errorKind" ((PLit (LInt 6))) (EVar "Closed"))
(DFunDef false "errorKind" (PWild) (EVar "Other"))
(DTypeSig false "fileError" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "FileError")))
(DFunDef false "fileError" ((PTuple (PVar "kind") (PVar "message"))) (ERecordCreate "FileError" ((fa "kind" (EApp (EVar "errorKind") (EVar "kind"))) (fa "message" (EVar "message")))))
(DData Abstract "Reader" ("path") ((variant "Reader" (ConPos (TyQual (TyCon "String") "path") (TyCon "Int") (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int")))))) ())
(DData Abstract "Writer" ("path") ((variant "Writer" (ConPos (TyQual (TyCon "String") "path") (TyCon "Int") (TyApp (TyCon "Ref") (TyTuple (TyApp (TyCon "List") (TyCon "Bytes")) (TyCon "Int")))))) ())
(DTypeSig true "openReader" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Reader") (TyVar "path"))))))
(DFunDef false "openReader" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Reader") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)) (ELit (LInt 0))))))) (EApp (EVar "fileOpenReadRaw") (EVar "path")))))
(DTypeSig true "openWriter" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyApp (TyCon "Writer") (TyVar "path"))))))
(DFunDef false "openWriter" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "token")) (EApp (EApp (EApp (EVar "Writer") (EVar "path")) (EVar "token")) (EApp (EVar "Ref") (ETuple (EListLit) (ELit (LInt 0))))))) (EApp (EVar "fileOpenWriteRaw") (EVar "path")))))
(DTypeSig true "read" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))
(DFunDef false "read" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "count")) (EIf (EBinOp "<" (EDictApp "count") (ELit (LInt 0))) (EApp (EVar "Err") (ERecordCreate "FileError" ((fa "kind" (EVar "InvalidInput")) (fa "message" (ELit (LString "read count out of range")))))) (EMatch (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 0))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "fileError") (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EApp (EVar "readBuffered") (EVar "path")) (EVar "token")) (EVar "buffer")) (EDictApp "count"))))))
(DTypeSig false "readBuffered" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyTuple (TyCon "Bytes") (TyCon "Int"))) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Bytes"))))))))
(DFunDef false "readBuffered" ((PVar "path") (PVar "token") (PVar "buffer") (PVar "count")) (EBlock (DoLet false false (PTuple (PVar "available") (PVar "start")) (EUnOp "!" (EVar "buffer"))) (DoExpr (EIf (EBinOp "==" (EDictApp "count") (ELit (LInt 0))) (EApp (EVar "Ok") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit))) (EIf (EBinOp "<" (EVar "start") (EApp (EVar "B.length") (EVar "available"))) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EMethodRef "min") (EDictApp "count")) (EBinOp "-" (EApp (EVar "B.length") (EVar "available")) (EVar "start"))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EVar "available") (EVar "end")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EVar "end")) (EVar "available"))))) (EMatch (EApp (EApp (EApp (EVar "fileReadRaw") (EVar "path")) (EVar "token")) (ELit (LInt 8192))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "fileError") (EVar "e")))) (arm (PCon "Ok" (PVar "raw")) () (EBlock (DoLet false false (PVar "available") (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "raw"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EVar "available") (EApp (EApp (EMethodRef "min") (EDictApp "count")) (EApp (EVar "B.length") (EVar "available")))))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "B.take") (EDictApp "count")) (EVar "available"))))))))))))
(DTypeSig true "write" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "write" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") (PVar "buffer"))) (PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EApp (EVar "fileWriteRaw") (EVar "path")) (EVar "token")) (EArrayLit)))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (ELet false (PTuple (PVar "parts") (PVar "size")) (EUnOp "!" (EVar "buffer")) (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EBinOp "<=" (EApp (EVar "B.length") (EVar "bytes")) (EBinOp "-" (ELit (LInt 8192)) (EVar "size"))) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EBinOp "::" (EVar "bytes") (EVar "parts")) (EBinOp "+" (EVar "size") (EApp (EVar "B.length") (EVar "bytes")))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "flush") (EVar "writer"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EIf (EBinOp ">=" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 8192))) (EApp (EApp (EApp (EVar "writeChunks") (EVar "path")) (EVar "token")) (EVar "bytes")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EListLit (EVar "bytes")) (EApp (EVar "B.length") (EVar "bytes"))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))
(DTypeSig false "writeChunks" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))))
(DFunDef false "writeChunks" ((PVar "path") (PVar "token") (PVar "bytes")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp "==" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "start") (EBinOp "*" (EVar "lo") (ELit (LInt 8192)))) (DoLet false false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EMethodRef "min") (ELit (LInt 8192))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "start"))))) (DoExpr (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EApp (EVar "fileWriteRaw") (EVar "path")) (EVar "token")) (EApp (EVar "B.toArray") (EApp (EApp (EApp (EVar "B.sliceClamped") (EVar "start")) (EVar "end")) (EVar "bytes"))))))) (ELet false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi"))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "+" (ELit (LInt 1)) (EBinOp "/" (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 1))) (ELit (LInt 8192)))))))
(DTypeSig true "flush" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "flush" ((PCon "Writer" (PVar "path") (PVar "token") (PVar "buffer"))) (EBlock (DoLet false false (PTuple (PVar "parts") PWild) (EUnOp "!" (EVar "buffer"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "fileWriteRaw") (EVar "path")) (EVar "token")) (EApp (EVar "B.toArray") (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "parts"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "fileError") (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EListLit) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))))
(DTypeSig true "seekReader" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "seekReader" ((PCon "Reader" (PVar "path") (PVar "token") (PVar "buffer")) (PVar "offset")) (EMatch (EApp (EApp (EApp (EVar "fileSeekReadRaw") (EVar "path")) (EVar "token")) (EVar "offset")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "fileError") (EVar "e")))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "buffer")) (ETuple (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit)) (ELit (LInt 0))))) (DoExpr (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig true "seekWriter" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit"))))))
(DFunDef false "seekWriter" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") PWild)) (PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "flush") (EVar "writer"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EApp (EVar "fileSeekWriteRaw") (EVar "path")) (EVar "token")) (EVar "offset"))))))))
(DTypeSig true "closeReader" (TyFun (TyApp (TyCon "Reader") (TyVar "p")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "closeReader" ((PCon "Reader" (PVar "path") (PVar "token") PWild)) (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EVar "fileCloseReadRaw") (EVar "path")) (EVar "token"))))
(DTypeSig true "closeWriter" (TyFun (TyApp (TyCon "Writer") (TyVar "p")) (TyEffect ((atom "FileWrite" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyCon "Unit")))))
(DFunDef false "closeWriter" ((PAs "writer" (PCon "Writer" (PVar "path") (PVar "token") PWild))) (EBlock (DoLet false false (PVar "flushed") (EApp (EVar "flush") (EVar "writer"))) (DoLet false false (PVar "closed") (EApp (EApp (EVar "mapErr") (EVar "fileError")) (EApp (EApp (EVar "fileCloseWriteRaw") (EVar "path")) (EVar "token")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EVar "flushed")) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PLit LUnit) () (EVar "closed"))))))))
(DTypeSig true "withReader" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Reader") (TyVar "path")) (TyEffect ((atom "FileRead" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileRead" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withReader" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openReader") (EVar "path"))) (ELam ((PVar "reader")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "reader")) (ELet false (PVar "closed") (EApp (EVar "closeReader") (EVar "reader")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
(DTypeSig true "withWriter" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyApp (TyCon "Writer") (TyVar "path")) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a")))) (TyEffect ((atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "FileError")) (TyVar "a"))))))
(DFunDef false "withWriter" ((PVar "path") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "openWriter") (EVar "path"))) (ELam ((PVar "writer")) (ELet false (PVar "result") (EApp (EVar "body") (EVar "writer")) (ELet false (PVar "closed") (EApp (EVar "closeWriter") (EVar "writer")) (EApp (EApp (EVar "$core.andThen") (EVar "result")) (ELam ((PVar "value")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "value"))) (EVar "closed")))))))))
