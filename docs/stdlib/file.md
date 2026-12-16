# file

Scoped binary file access with explicit read and write failures.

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
  = FileError { kind : FileErrorKind, path : String, message : String }
```

A file error with a portable category, the path it is about and the host's diagnostic.

Instances: `Eq`, `Debug`, [`Display`](#display-fileerror)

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

## `openAppender`

```
openAppender : (path : String) -> <FileWrite path> Result FileError (Writer path)
openAppender path
```

Opens a file for appending, creating it if needed.

Every write goes to the end of the file, whatever offset `seekWriter` last
set.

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

The callback receives the accumulator and the next line, read as `readLine`
reads it: without its LF, and without a CR just before that LF, so a file
with CRLF line ends gives the same lines as one with LF. A callback error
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

The bytes of one call are never split: they reach the file in one host
write, together with whatever was buffered before them or on their own. So
on a writer from `openAppender`, the bytes of one call land at the end of
the file in one piece even while another process appends to it.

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

## `withAppender`

```
withAppender : (path : String) -> (Writer path -> <FileWrite path | e> Result FileError a) -> <FileWrite path | e> Result FileError a
withAppender path body
```

Opens an appender, runs `body`, and closes it when `body` returns.
A callback error takes precedence over a close error.

## `sameContent`

```
sameContent : (a : String) -> (b : String) -> <FileRead a, FileRead b> Result FileError Bool
sameContent a b
```

Whether two regular files hold the same bytes, links followed.

Files of different sizes differ without being read. Otherwise both are read
in blocks and the answer is `False` at the first block that differs, so a
file is never held whole. A file against itself is `Ok True`.

An `Err`'s `path` names the file it is about. A directory, or any other path that is not a regular file, is an `Err` of kind
`WrongKind`, and a missing path is one of kind `NotFound`. Both files are
closed on every path.

## `readBytes`

```
readBytes : (path : String) -> <FileRead path> Result FileError Bytes
readBytes path
```

The whole file at `path` as bytes, links followed.

The file is opened, read to its end and closed, on every path. A missing
path is an `Err` of kind `NotFound`, and a directory one of kind
`WrongKind`; the `Err`'s `path` names the file. Reading a file in pieces,
or one too large to hold, is what `withReader` and `read` are for.

```medaka
> map B.length (readBytes "stdlib/no-such-read-bytes-file")
Err (FileError { kind = NotFound, path = "stdlib/no-such-read-bytes-file", message = "No such file or directory" })
```

## Instances

### `Display FileError`

```
impl Display FileError
```

`display` renders the path and the host's diagnostic.

