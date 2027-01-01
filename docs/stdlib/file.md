# file

Open files, read or written a piece at a time.

Import it in either form:

```
import file               -- File.withReader
import file.{withReader}  -- withReader
```

Use it for a file too large to hold in memory, to read from the middle of
one with `seekReader`, or to write many small pieces without opening the
file for each. For a whole file at once, `fs.readFile` and `fs.writeFile`
are shorter.

`withReader`, `withWriter` and `withAppender` open a file, hand it to a
callback, and close it when the callback returns, with an error or without.
A reader or writer opened with `openReader`, `openWriter` or `openAppender`
stays open until it is closed. Every read, write and seek checks that the
program may still use that path. Callers that share a handle across threads
must serialize its operations, including close.

These functions read the first block of a file, read its first line, and
count its lines:

```medaka
import file as F
import bytes.{Bytes}
import io_error.{IoError}

firstBlock : (path : String) -> <FileRead path> Result IoError Bytes
firstBlock path = F.withReader path (reader => F.read reader 4096)

firstLine : (path : String) -> <FileRead path> Result IoError (Option String)
firstLine path = F.withReader path F.readLine

countLines : (path : String) -> <FileRead path> Result IoError Int
countLines path = F.withReader path (r => F.foldLines r (n _ => Ok (n + 1)) 0)

main = println (debug (countLines "input.txt"))
```

A writer can call `write` repeatedly and use `flush` to report a buffered
write failure before closing. Both scoped operations report a close failure
when the callback succeeded.

A failure is an `io_error.IoError`: its kind gives a portable category,
its subject names the file the failure is about and its message carries
the host's detail. `display` renders it as the path, then the message.

Stream operations run in native programs, native tests and `medaka run`.
The Wasm target does not provide stream handles, and its target check
rejects programs that reach them.

## `Reader`

```
data Reader (path : Authority FileRead)  -- abstract: the constructors are not exported
```

An open byte reader, with the authority of its path.

[Source of `Reader`](../../stdlib/file.mdk#L78)

## `Writer`

```
data Writer (path : Authority FileWrite)  -- abstract: the constructors are not exported
```

An open byte writer, with the authority of its path.

[Source of `Writer`](../../stdlib/file.mdk#L82)

## `openReader`

```
openReader : (path : String) -> <FileRead path> Result IoError (Reader path)
openReader path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Reader`](#reader)

Opens a file for reading.

[Source of `openReader`](../../stdlib/file.mdk#L86)

## `openWriter`

```
openWriter : (path : String) -> <FileWrite path> Result IoError (Writer path)
openWriter path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Writer`](#writer)

Opens a file for writing, creating it if needed and truncating its contents.

[Source of `openWriter`](../../stdlib/file.mdk#L96)

## `openAppender`

```
openAppender : (path : String) -> <FileWrite path> Result IoError (Writer path)
openAppender path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Writer`](#writer)

Opens a file for appending, creating it if needed.

Every write goes to the end of the file, whatever offset `seekWriter` last
set.

[Source of `openAppender`](../../stdlib/file.mdk#L107)

## `read`

```
read : Reader p -> Int -> <FileRead p> Result IoError Bytes
read _ count
```

Types: [`Reader`](#reader), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Bytes`](bytes.md#bytes-1)

Reads up to `count` bytes. A read may return fewer bytes than requested.
An empty result means end of file when `count` is positive. A zero count
returns empty bytes, and a negative count is an error.

[Source of `read`](../../stdlib/file.mdk#L117)

## `readUntil`

```
readUntil : Reader p -> U8 -> <FileRead p> Result IoError (Option Bytes)
readUntil _ delimiter
```

Types: [`Reader`](#reader), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Option`](core.md#option), [`Bytes`](bytes.md#bytes-1)

Reads through the next occurrence of a byte, including the delimiter.

Returns `None` at end of file when no bytes remain. A final unterminated
record is returned once. The reader retains bytes after the delimiter for
the next operation, so this can be mixed with `read` and `seekReader`.
Memory usage grows with the record being read. On an I/O failure, bytes
already consumed from the reader are not restored.

[Source of `readUntil`](../../stdlib/file.mdk#L164)

## `readLine`

```
readLine : Reader p -> <FileRead p> Result IoError (Option String)
readLine reader
```

Types: [`Reader`](#reader), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Option`](core.md#option)

Reads one UTF-8 line from a reader.

The terminating LF and a CR immediately before it are removed. A final
line without LF retains its bytes, including a trailing CR. An empty file
has no lines and a trailing LF does not add an extra line. Malformed UTF-8
returns `io_error.InvalidData` after consuming the line, so reading may continue.
The line and the reader's buffer occupy memory while the line is read.

[Source of `readLine`](../../stdlib/file.mdk#L221)

## `foldLines`

```
foldLines : Reader p -> (a -> String -> <FileRead p | e> Result IoError a) -> a -> <FileRead p | e> Result IoError a
foldLines reader f initial
```

Types: [`Reader`](#reader), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Folds UTF-8 lines from left to right, stopping at the first failure.

The callback receives the accumulator and the next line, read as `readLine`
reads it: without its LF, and without a CR just before that LF, so a file
with CRLF line ends gives the same lines as one with LF. A callback error
is returned immediately, leaving the reader positioned after that line.
Each line is read and released before the next one is requested, apart from
values retained by the callback in its accumulator.

[Source of `foldLines`](../../stdlib/file.mdk#L246)

## `write`

```
write : Writer p -> Bytes -> <FileWrite p> Result IoError Unit
write writer bytes
```

Types: [`Writer`](#writer), [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Buffers bytes to write, flushing when the buffer fills.
Call `flush` or `closeWriter` to report a deferred write failure. A failure
can occur after part of the input was written. After a host write failure
the writer refuses further writes and seeks, and can still be closed.

The bytes of one call are never split: they reach the file in one host
write, together with whatever was buffered before them or on their own. So
on a writer from `openAppender`, the bytes of one call land at the end of
the file in one piece even while another process appends to it.

[Source of `write`](../../stdlib/file.mdk#L318)

## `flush`

```
flush : Writer p -> <FileWrite p> Result IoError Unit
```

Types: [`Writer`](#writer), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Writes buffered bytes to the file, reporting any failure. Does not call `fsync`.

[Source of `flush`](../../stdlib/file.mdk#L347)

## `seekReader`

```
seekReader : Reader p -> Int -> <FileRead p> Result IoError Unit
seekReader _ offset
```

Types: [`Reader`](#reader), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Moves the reader to an absolute byte offset from the start of the file.

[Source of `seekReader`](../../stdlib/file.mdk#L356)

## `seekWriter`

```
seekWriter : Writer p -> Int -> <FileWrite p> Result IoError Unit
seekWriter writer offset
```

Types: [`Writer`](#writer), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Flushes pending bytes, then moves the writer to an absolute byte offset
from the start of the file.

[Source of `seekWriter`](../../stdlib/file.mdk#L367)

## `closeReader`

```
closeReader : Reader p -> <FileRead p> Result IoError Unit
```

Types: [`Reader`](#reader), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Closes the reader, reporting a close failure.

[Source of `closeReader`](../../stdlib/file.mdk#L374)

## `closeWriter`

```
closeWriter : Writer p -> <FileWrite p> Result IoError Unit
closeWriter writer
```

Types: [`Writer`](#writer), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Closes the writer, reporting a close failure.

[Source of `closeWriter`](../../stdlib/file.mdk#L380)

## `withReader`

```
withReader : (path : String) -> (Reader path -> <FileRead path | e> Result IoError a) -> <FileRead path | e> Result IoError a
withReader path body
```

Types: [`Reader`](#reader), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Opens a reader, runs `body`, and closes it when `body` returns.
A callback error takes precedence over a close error.

[Source of `withReader`](../../stdlib/file.mdk#L391)

## `withWriter`

```
withWriter : (path : String) -> (Writer path -> <FileWrite path | e> Result IoError a) -> <FileWrite path | e> Result IoError a
withWriter path body
```

Types: [`Writer`](#writer), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Opens a writer, runs `body`, and closes it when `body` returns.
A callback error takes precedence over a close error.

[Source of `withWriter`](../../stdlib/file.mdk#L404)

## `withAppender`

```
withAppender : (path : String) -> (Writer path -> <FileWrite path | e> Result IoError a) -> <FileWrite path | e> Result IoError a
withAppender path body
```

Types: [`Writer`](#writer), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Opens an appender, runs `body`, and closes it when `body` returns.
A callback error takes precedence over a close error.

[Source of `withAppender`](../../stdlib/file.mdk#L417)

## `sameContent`

```
sameContent : (a : String) -> (b : String) -> <FileRead a, FileRead b> Result IoError Bool
sameContent a b
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Whether two regular files hold the same bytes, links followed.

Files of different sizes differ without being read. Otherwise both are read
in blocks and the answer is `False` at the first block that differs, so a
file is never held whole. A file against itself is `Ok True`.

An `Err`'s subject names the file it is about. A directory is an `Err` of
kind `io_error.IsADirectory`, any other path that is not a regular file is
one of kind `io_error.InvalidInput`, and a missing path is one of kind
`io_error.NotFound`. Both files are closed on every path.

[Source of `sameContent`](../../stdlib/file.mdk#L438)

