# file

Scoped binary file access with explicit read and write failures.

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

firstLine : (path : String) -> <FileRead path> Result F.FileError (Option String)
firstLine path = F.withReader path (reader => F.readLine reader)

countLines : (path : String) -> <FileRead path> Result F.FileError Int
countLines path =
F.withReader path (reader => F.foldLines reader (n _ => Ok (n + 1)) 0)

main = match firstBlock "input.bin"
Ok block => println (B.length block)
Err error => eprintln error.message
```

The reader can also return UTF-8 lines and fold over them.

A writer can call `write` repeatedly and use `flush` to report a buffered
write failure before closing. Both scoped operations report a close failure
when the callback succeeded. `FileError.kind` gives a portable category and
`FileError.message` carries the host's detail.

Stream operations run in native programs, native tests, and `medaka run`
with the eval engine. The VM and Wasm targets do not currently provide
stream handles. Wasm target checking rejects programs that reach them.

## `FileErrorKind`

```
data FileErrorKind
  = NotFound
  | PermissionDenied
  | AlreadyExists
  | InvalidInput
  | WrongKind
  | Closed
  | Other
```

The portable category of a file operation failure.

Instances: `Eq`, `Debug`

## `FileError`

```
data FileError
  = FileError { kind : FileErrorKind, message : String }
```

A file error with a portable category and the host's diagnostic.

Instances: `Eq`, `Debug`

## `Reader`

```
data Reader (path : Authority FileRead)  -- abstract: the constructors are not exported
```

An open byte reader, with the authority of its path.

## `Writer`

```
data Writer (path : Authority FileWrite)  -- abstract: the constructors are not exported
```

An open byte writer, with the authority of its path.

## `openReader`

```
openReader : (path : String) -> <FileRead path> Result FileError (Reader path)
openReader path
```

Opens a file for reading.

## `openWriter`

```
openWriter : (path : String) -> <FileWrite path> Result FileError (Writer path)
openWriter path
```

Opens a file for writing, creating it if needed and truncating its contents.

## `read`

```
read : Reader p -> Int -> <FileRead p> Result FileError Bytes
read _ count
```

Reads up to `count` bytes. A read may return fewer bytes than requested.
An empty result means end of file when `count` is positive. A zero count
returns empty bytes, and a negative count is an error.

## `readUntil`

```
readUntil : Reader p -> U8 -> <FileRead p> Result FileError (Option Bytes)
readUntil _ delimiter
```

Reads through the next occurrence of a byte, including the delimiter.

Returns `None` at end of file when no bytes remain. A final unterminated
record is returned once. The reader retains bytes after the delimiter for
the next operation, so this can be mixed with `read` and `seekReader`.
Memory usage grows with the record being read. On an I/O failure, bytes
already consumed from the reader are not restored.

## `readLine`

```
readLine : Reader p -> <FileRead p> Result FileError (Option String)
readLine reader
```

Reads one UTF-8 line from a reader.

The terminating LF and a CR immediately before it are removed. A final
line without LF retains its bytes, including a trailing CR. An empty file
has no lines and a trailing LF does not add an extra line. Malformed UTF-8
returns `InvalidInput` after consuming the line, so reading may continue.
The line and the reader's buffer occupy memory while the line is read.

## `foldLines`

```
foldLines : Reader p -> (a -> String -> <FileRead p | e> Result FileError a) -> a -> <FileRead p | e> Result FileError a
foldLines reader f initial
```

Folds UTF-8 lines from left to right, stopping at the first failure.

The callback receives the accumulator and the next line. A callback error
is returned immediately, leaving the reader positioned after that line.
Each line is read and released before the next one is requested, apart from
values retained by the callback in its accumulator.

## `write`

```
write : Writer p -> Bytes -> <FileWrite p> Result FileError Unit
write writer bytes
```

Buffers bytes to write, flushing when the buffer fills.
Call `flush` or `closeWriter` to report a deferred write failure. A failure
can occur after part of the input was written. After a host write failure
the writer refuses further writes and seeks, and can still be closed.

## `flush`

```
flush : Writer p -> <FileWrite p> Result FileError Unit
```

Writes buffered bytes to the file, reporting any failure. Does not call `fsync`.

## `seekReader`

```
seekReader : Reader p -> Int -> <FileRead p> Result FileError Unit
seekReader _ offset
```

Moves the reader to an absolute byte offset from the start of the file.

## `seekWriter`

```
seekWriter : Writer p -> Int -> <FileWrite p> Result FileError Unit
seekWriter writer offset
```

Flushes pending bytes, then moves the writer to an absolute byte offset
from the start of the file.

## `closeReader`

```
closeReader : Reader p -> <FileRead p> Result FileError Unit
```

Closes the reader, reporting a close failure.

## `closeWriter`

```
closeWriter : Writer p -> <FileWrite p> Result FileError Unit
closeWriter writer
```

Closes the writer, reporting a close failure.

## `withReader`

```
withReader : (path : String) -> (Reader path -> <FileRead path | e> Result FileError a) -> <FileRead path | e> Result FileError a
withReader path body
```

Opens a reader, runs `body`, and closes it when `body` returns.
A callback error takes precedence over a close error.

## `withWriter`

```
withWriter : (path : String) -> (Writer path -> <FileWrite path | e> Result FileError a) -> <FileWrite path | e> Result FileError a
withWriter path body
```

Opens a writer, runs `body`, and closes it when `body` returns.
A callback error takes precedence over a close error.

