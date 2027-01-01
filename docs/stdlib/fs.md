# fs

Files and directories: reading, writing, copying, listing, searching and
removing them.

Import it in either form:

```
import fs              -- Fs.walkFiles
import fs.{walkFiles}  -- walkFiles
```

Use this module for a program's files. `readFile` and `readLines` take in
a whole file, `writeFile` and `appendFile` write one, and `editFile` changes
the text of one. `listDir` gives the names in a directory, and `walkFiles`
and `glob` find files in a whole tree.

```medaka
import fs.{readLines}

main = match readLines "notes.txt"
  Ok found => println "\{length found} lines"
  Err e => println "no line count: \{e}"
```

Two other modules are close to this one. `file` reads and writes a piece at
a time, for a file too large to hold in memory. `path` joins paths and takes
them apart without touching the disk.

Nearly every function here returns `Result IoError a`. An `io_error.IoError`
has a kind to branch on, such as `io_error.NotFound` or
`io_error.AlreadyExists`, the path the failure is about, and the host's code
and message; `display` renders it as `<path>: <message>`. A failed
`copyFile` is about the source until it has been read and the destination
after, and a failed `rename` names its first path.

`readFile`, `writeFile`, `listDir` and some others also exist as primitives
in scope without an import. A primitive returns `Result String a`, where the
text begins with the error's code: `"ENOENT: <path>: No such file or
directory"`. `errCode` reads the code, and `io_error.fromHostTextAt` turns
the whole text into an `IoError`. A name imported from this module, or
written `Fs.readFile`, is always the one described on this page.
`fileExists`, `pathEntryExists`, `statFile` and `isSymlink` are primitives
only.

A path that holds a NUL is refused as `io_error.InvalidInput` before any
file is touched, and `fileExists` answers `False` for it.

`medaka run`, `medaka repl`, `medaka test` and a built program use the real
filesystem. `medaka test --engines eval` and `medaka repl --engine eval` have
no file access and reject a program that needs it; [ENGINES](ENGINES.md) has
the details for every engine.

## Files and directories

### `readFile`

```
readFile : (path : String) -> <FileRead path> Result IoError String
readFile path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

The contents of a file as a string, or `Err` when it cannot be read.

A file that is not valid UTF-8 is an `Err`; read it with `readFileBytes`.

```medaka
> map (startsWith "# Security") (readFile "SECURITY.md")
Ok True
> mapErr (e => e.kind) (readFile "no-such-file.txt")
Err NotFound
```

[Source of `readFile`](../../stdlib/fs.mdk#L69)

### `readFileBytes`

```
readFileBytes : (path : String) -> <FileRead path> Result IoError Bytes
readFileBytes path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`Bytes`](bytes.md#bytes-1)

The contents of a file as bytes, or `Err` when it cannot be read.

```medaka
> mapErr (e => e.kind) (readFileBytes "stdlib/no-such-entry-doctest")
Err NotFound
```

[Source of `readFileBytes`](../../stdlib/fs.mdk#L80)

### `readLines`

```
readLines : (path : String) -> <FileRead path> Result IoError (List String)
readLines path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

The lines of a file, or `Err` when the file cannot be read.

Lines are split on `\n`, with a `\r` before it removed. A trailing
newline does not produce a final empty line. `string.splitLines` reads
text already in hand, such as `readAll ()`, the same way.

```medaka
> mapErr (e => e.kind) (readLines "stdlib/no-such-entry-doctest")
Err NotFound
```

[Source of `readLines`](../../stdlib/fs.mdk#L95)

### `writeFilePrivate`

```
writeFilePrivate : (path : String) -> String -> <FileWrite path> Result IoError Unit
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

See [file modes and private writes](file_mode.md).

[Source of `writeFilePrivate`](../../stdlib/fs.mdk#L100)

### `writeFile`

```
writeFile : (path : String) -> String -> <FileWrite path> Result IoError Unit
writeFile path text
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Writes a string to a file, replacing any existing contents.

The file is made when it does not exist; its directory is not. The write
is not atomic: use `replaceDurably` where a reader must never see half of
it.

```medaka
import fs.{writeFile}

main = match writeFile "report.txt" "total 42\n"
  Ok () => println "wrote report.txt"
  Err e => println "no report: \{e}"
```

[Source of `writeFile`](../../stdlib/fs.mdk#L115)

### `writeFileBytes`

```
writeFileBytes : (path : String) -> Bytes -> <FileWrite path> Result IoError Unit
writeFileBytes path content
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Writes bytes to a file, replacing any existing contents.

The file is made when it does not exist; its directory is not.

[Source of `writeFileBytes`](../../stdlib/fs.mdk#L122)

### `appendFile`

```
appendFile : (path : String) -> String -> <FileWrite path> Result IoError Unit
appendFile path text
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Appends a string to a file, making the file when it does not exist.

The text is added as it is, so a line needs its own newline:

```medaka
import fs.{appendFile}
import io_error.{IoError}

record : String -> <FileWrite "history.log"> Result IoError Unit
record line = appendFile "history.log" "\{line}\n"
```

[Source of `appendFile`](../../stdlib/fs.mdk#L140)

### `listDir`

```
listDir : (path : String) -> <FileRead path> Result IoError (List String)
listDir path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

The names of the entries in a directory, in no particular order.

The names are bare, without the directory in front. A name whose bytes are
not valid UTF-8 reads with U+FFFD in their place, so it may not open the
entry it came from. Sort the names, or walk with `walkFiles`, for a stable
order.

```medaka
> mapErr (e => e.kind) (listDir "stdlib/fs.mdk")
Err NotADirectory
```

[Source of `listDir`](../../stdlib/fs.mdk#L154)

### `makeDir`

```
makeDir : (path : String) -> <FileWrite path> Result IoError Unit
makeDir path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Makes a directory.

The parent must exist, and a path that exists already is an `Err` of kind
`io_error.AlreadyExists`. `makeDirAll` makes the parents too and accepts a
directory that is already there.

```medaka
> mapErr (e => e.kind) (makeDir "stdlib")
Err AlreadyExists
```

[Source of `makeDir`](../../stdlib/fs.mdk#L166)

### `removeFile`

```
removeFile : (path : String) -> <FileWrite path> Result IoError Unit
removeFile path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Deletes a file.

A directory is an `Err`: `removeDir` deletes an empty one and `removeTree`
a whole tree.

A file that is already gone is an error too, and a cleanup step can let that
one pass:

```medaka
import fs.{removeFile}
import io_error.{IoError, Kind(..)}

discard : (path : String) -> <FileWrite path> Result IoError Unit
discard path = match removeFile path
  Err e if e.kind == NotFound => Ok ()
  other => other
```

[Source of `removeFile`](../../stdlib/fs.mdk#L187)

### `removeDir`

```
removeDir : (path : String) -> <FileWrite path> Result IoError Unit
removeDir path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Deletes an empty directory.

A directory that still has entries is an `Err` of kind
`io_error.DirectoryNotEmpty`; `removeTree` deletes one with its contents.

[Source of `removeDir`](../../stdlib/fs.mdk#L195)

### `rename`

```
rename : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst> Result IoError Unit
rename src dst
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Moves or renames a path, replacing a file that is already at the
destination.

A source that is a symbolic link is refused, with an `Err` of kind
`io_error.NotCapable`: moving a link changes what a name resolves to, and
`renameLink` does that. A failure is about the source path, and a
destination that the granted authority refuses is about the destination.

This keeps the last log of an earlier run under a second name:

```medaka
import fs.{rename}
import io_error.{IoError}

rotate : Unit ->
  <FileWrite "run.log", FileWrite "run.log.old"> Result IoError Unit
rotate () = rename "run.log" "run.log.old"
```

[Source of `rename`](../../stdlib/fs.mdk#L217)

### `renameLink`

```
renameLink : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result IoError Unit
renameLink src dst
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Moves or renames a symbolic link, replacing a file that is already at
the destination.

The text the link holds is not read or changed, so a relative target is
read against the link's new directory. A source that is not a link is an
`Err` of kind `io_error.InvalidInput`. A failure is about the source
path, and a destination that the granted authority refuses is about the
destination.

A link cannot be given a new target in place. To repoint one, make the new
link beside it and move it over the old one, so that the name always leads
somewhere:

```medaka
import fs.{createSymlink, renameLink}
import io_error.{IoError}

-- Makes `current` lead to `release`, a directory such as "releases/42".
activate : String -> <FileWrite, FileLink> Result IoError Unit
activate release = do
  createSymlink release "current.new"
  renameLink "current.new" "current"
```

[Source of `renameLink`](../../stdlib/fs.mdk#L246)

### `canonicalizePath`

```
canonicalizePath : (path : String) -> <FileRead path> Result IoError String
canonicalizePath path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

The absolute path with `.`, `..` and symbolic links resolved.

The path must exist: a missing one is an `Err` of kind `io_error.NotFound`.

```medaka
> mapErr (e => e.kind) (canonicalizePath "stdlib/no-such-entry-doctest")
Err NotFound
```

[Source of `canonicalizePath`](../../stdlib/fs.mdk#L278)

### `readLink`

```
readLink : (path : String) -> <FileRead path> Result IoError String
readLink path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

The text a symbolic link holds, as it was stored.

A relative target stays relative and is not resolved. A path that is not a
link is an `Err` of kind `io_error.InvalidInput`.

```medaka
> mapErr (e => e.kind) (readLink "stdlib/fs.mdk")
Err InvalidInput
```

[Source of `readLink`](../../stdlib/fs.mdk#L290)

### `createSymlink`

```
createSymlink : (target : String) -> (path : String) -> <FileWrite path, FileLink> Result IoError Unit
createSymlink target path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Makes `path` a symbolic link that holds `target`.

The target is stored as written and need not exist. Nothing is replaced: a
`path` that exists, of any kind, is an `Err` of kind
`io_error.AlreadyExists`.

[Source of `createSymlink`](../../stdlib/fs.mdk#L299)

### `fileMode`

```
fileMode : (path : String) -> <FileRead path> Result IoError Int
fileMode path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

A path's permission bits, `0` to `4095`.

`0o600` is `rw-------`. A symbolic link is followed.

```medaka
import fs.{fileMode}
import io_error.{IoError}

-- Whether anyone but the owner has access to the file.
isShared : (path : String) -> <FileRead path> Result IoError Bool
isShared path = map (mode => bitAnd mode 0o077 /= 0) (fileMode path)
```

[Source of `fileMode`](../../stdlib/fs.mdk#L318)

### `setFileMode`

```
setFileMode : (path : String) -> Int -> <FileWrite path> Result IoError Unit
setFileMode path mode
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sets a path's permission bits.

The mode must lie in `0` to `4095`: `0o755` is `rwxr-xr-x`. A symbolic
link is not followed.

```medaka
import fs.{setFileMode, writeFile}
import io_error.{IoError}

writeScript : (path : String) -> String -> <FileWrite path> Result IoError Unit
writeScript path body = do
  writeFile path "#!/bin/sh\n\{body}"
  setFileMode path 0o755
```

[Source of `setFileMode`](../../stdlib/fs.mdk#L336)

### `setModifiedTime`

```
setModifiedTime : (path : String) -> Float -> <FileWrite path> Result IoError Unit
setModifiedTime path seconds
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Sets a file's modification time, in seconds since the Unix epoch.

The access time is set to the same instant, and a symbolic link is
followed. A time that is negative or not finite is an `Err`.

`copyFile` does not keep the time of the source. This does:

```medaka
import fs.{copyFile, setModifiedTime, stat}
import io_error.{IoError}

copyWithTime : (src : String) ->
  (dst : String) ->
  <FileRead src, FileWrite dst> Result IoError Unit
copyWithTime src dst = do
  copyFile src dst
  found <- stat src
  setModifiedTime dst found.mtime
```

[Source of `setModifiedTime`](../../stdlib/fs.mdk#L360)

### `fsync`

```
fsync : (path : String) -> <FileWrite path> Result IoError Unit
fsync path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Flushes a file's or a directory's contents to durable storage.

A `rename` is durable once its containing directory is flushed.

[Source of `fsync`](../../stdlib/fs.mdk#L370)

## Metadata

### `FileStat`

```
data FileStat
  = FileStat { size : Int, isDir : Bool, isFile : Bool, mtime : Float }
```

What `stat` reports about a path: its size in bytes, whether it is a
directory, whether it is a regular file, and its modification time in
seconds since the Unix epoch, with the fraction the file system keeps, so
two writes in the same second can tell apart.

Instances: `Eq`, `Debug`

[Source of `FileStat`](../../stdlib/fs.mdk#L380)

### `stat`

```
stat : (path : String) -> <FileRead path> Result IoError FileStat
stat p
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`FileStat`](#filestat)

The metadata of a path as a `FileStat`, or `Err` when the path cannot
be examined, for instance because it does not exist.

```medaka
import fs.{stat}

-- Whether the file made from the source is missing or older than it.
isStale : String -> String -> <FileRead> Bool
isStale source output = match (stat source, stat output)
  (Ok from, Ok made) => made.mtime < from.mtime
  _ => True
```

[Source of `stat`](../../stdlib/fs.mdk#L399)

### `isDir`

```
isDir : (path : String) -> <FileRead path> Result IoError Bool
isDir p
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Whether a path is a directory, or `Err` when the path cannot be
examined, for instance because it does not exist: `fileExists` asks
that.

```medaka
> isDir "stdlib"
Ok True
> mapErr (e => e.kind) (isDir "no-such-directory")
Err NotFound
```

[Source of `isDir`](../../stdlib/fs.mdk#L414)

### `isFile`

```
isFile : (path : String) -> <FileRead path> Result IoError Bool
isFile p
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Whether a path is a regular file, or `Err` when the path cannot be
examined, for instance because it does not exist: `fileExists` asks
that.

```medaka
> isFile "stdlib"
Ok False
```

[Source of `isFile`](../../stdlib/fs.mdk#L424)

### `fileSize`

```
fileSize : (path : String) -> <FileRead path> Result IoError Int
fileSize p
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

The size of a file in bytes.

```medaka
import fs.{fileSize}

main = match fileSize "data.csv"
  Ok size if size > 100000000 => println "too large to read at once"
  Ok size => println "\{size} bytes"
  Err e => println "no data: \{e}"
```

[Source of `fileSize`](../../stdlib/fs.mdk#L438)

### `FileKind`

```
data FileKind
  = RegularFile
  | Directory
  | SymbolicLink
  | SpecialFile
```

What an entry is: a regular file, a directory, a symbolic link, or
anything else (a named pipe, a socket, a device).

Instances: `Eq`, `Debug`

[Source of `FileKind`](../../stdlib/fs.mdk#L444)

### `entryKind`

```
entryKind : (path : String) -> <FileRead path> Result IoError FileKind
entryKind path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`FileKind`](#filekind)

The kind of the entry at a path, judged without following a symbolic
link: a link is a `SymbolicLink` whatever it points at, a dangling one and
a link to a directory included.

A path that cannot be examined is an `Err`, for a missing one of kind
`io_error.NotFound`. Use it to branch on all four kinds with one call; when
only links matter, `isSymlink` alone is enough.

```medaka
> entryKind "stdlib"
Ok Directory
> entryKind "stdlib/fs.mdk"
Ok RegularFile
> mapErr (e => e.kind) (entryKind "stdlib/no-such-entry-doctest")
Err NotFound
```

[Source of `entryKind`](../../stdlib/fs.mdk#L465)

## Programs

### `findProgram`

```
findProgram : String -> <Env, FileRead> Option String
findProgram name
```

Types: [`Option`](core.md#option)

The path of a program, found as a shell finds it, or `None` when there is
no such program.

The answer is always an absolute path, which is what `process.run` and
`process.start` take.

A name that contains a `/` is not searched for: it is the answer when it
names a program, and is `None` otherwise. A relative one, such as
`./tool.sh`, is taken from the current directory, and nothing in it is
simplified: `./tool.sh` in `/work` is `/work/./tool.sh`. Any other name is
looked up in the directories of the `PATH` variable, in order, and the
answer is the first directory's entry of that name that is a program. An
empty `PATH` entry means the current directory, and a relative one is taken
from it. With `PATH` unset, or for the empty name, the answer is `None`.

A program here is a regular file with at least one execute permission bit
set. The check does not ask whether the current user may run it, so a file
that is executable only for another user is still found.

On most hosts `findProgram "sh"` is `Some "/usr/bin/sh"` or `Some
"/bin/sh"`.

```medaka
import fs.{findProgram}

main = match findProgram "git"
  Some path => println "using \{path}"
  None => println "install git first"
```

[Source of `findProgram`](../../stdlib/fs.mdk#L508)

## Operations

### `createNew`

```
createNew : (path : String) -> <FileWrite path> Result IoError Bool
createNew path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Creates an empty file at `path` only if nothing is there yet: `Ok True`
when this call created it, `Ok False` when the path already existed, file
or not. Of several programs creating the same path at once, exactly one
gets `Ok True`, so the file can serve as a lock or as the claim on a job.
The new file is readable and writable by its owner only (`0600`).

`Err` is a failure other than an existing path, such as a missing parent
directory.

```medaka
import fs.{createNew, removeFile}

main = match createNew "job.lock"
  Ok True =>
    println "working"
    resultOrPanic "job.lock" (removeFile "job.lock")
  Ok False => println "another run has the lock"
  Err e => println "cannot lock: \{e}"
```

[Source of `createNew`](../../stdlib/fs.mdk#L567)

### `copyFile`

```
copyFile : (src : String) -> (dst : String) -> <FileRead src, FileWrite dst> Result IoError Unit
copyFile src dst
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Copies the bytes of `src` to `dst`, replacing any existing `dst`.

A `dst` that did not exist gets the permission bits of `src`, so a script
that is executable stays executable. An existing `dst` keeps the mode it
had. Nothing else is kept: the owner, the group and the times of the copy
are those of a new file. On Wasm a new `dst` takes the default mode.

A read failure leaves the destination untouched, even when the paths
refer to the same file. Native programs, the evaluator, and the VM copy
in fixed-size chunks and need temporary disk space for the source bytes.
Wasm reads the whole source into memory before writing.

```medaka
import fs.{copyFile}

main = match copyFile "settings.toml" "settings.toml.bak"
  Ok () => println "saved a copy"
  Err e => println "no copy: \{e}"
```

[Source of `copyFile`](../../stdlib/fs.mdk#L590)

### `editFile`

```
editFile : (path : String) -> (String -> <e> Result String String) -> <FileRead path, FileWrite path | e> Result IoError Unit
editFile path f
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Rewrites the file at `path` with the result of `f` applied to its text.

`Err` from `f` writes nothing and is returned as an `io_error.InvalidData`
error about `path` whose message is `f`'s text. The file is written only
when the new text differs from what was read, so an unchanged edit leaves
the modification time alone. The write is a plain `writeFile`, not a durable
replace.

`f` may perform effects of its own. It runs once, after the file is read.

`string.replaceOnce` is an `Err` unless the text is there exactly once, so a
file that is not as expected is left as it was:

```medaka
import fs.{editFile}
import string.{replaceOnce}

main =
  editFile "medaka.toml" (replaceOnce "version = \"1.0\"" "version = \"1.1\"")
    |> resultOrPanic "version"
```

[Source of `editFile`](../../stdlib/fs.mdk#L628)

### `editFiles`

```
editFiles : List (String, String -> <e> Result String String) -> <FileRead, FileWrite | e> Result IoError Unit
editFiles edits
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Rewrites each file with the result of its function applied to its text,
and writes none of them unless every function answers `Ok`.

The files are read and their functions run in the order of the list. The
first file that cannot be found or read ends the call with an error about
its path, and the first function that answers `Err` with the error
`editFile` gives for it; nothing has been written. A file that is in the
list more than once, under one spelling of its path or several, has each
later function applied to the text the earlier ones left. A second hard
link to a file is not known for the same file.

The files are then written in the order they first appear, each only if
its text changed. A write that fails ends the call with its error, and
the files written before it stay written.

The paths are not in the type of this function as the path of `editFile`
is in its own, so a policy that grants `FileRead` or `FileWrite` for some
paths only refuses a program that calls it.

```medaka
import fs.{editFiles}
import string.{replaceOnce}

main =
  editFiles [
      ("medaka.toml", replaceOnce "version = \"1.0\"" "version = \"1.1\""),
      ("README.md", replaceOnce "Version 1.0" "Version 1.1"),
    ]
    |> resultOrPanic "version"
```

[Source of `editFiles`](../../stdlib/fs.mdk#L667)

### `copyTree`

```
copyTree : String -> String -> <FileRead, FileWrite> Result IoError Unit
copyTree src dst
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Copies the directory `src` to a new directory `dst`, every regular file
and every directory under it, empty ones included. Other entries (named
pipes, sockets, devices) are left out.

An empty `src` or `dst` is a `io_error.NotFound` error and nothing is
written. `dst` must not exist, of any kind, a dangling symbolic link
included: if it does the result is an `io_error.AlreadyExists` error about
`dst` and nothing is written. A `src` that is a file is a
`io_error.NotADirectory` error about `src`. The missing parents of `dst` are
created, as by `makeDirAll`. All of `src` is listed before the first write, so
a `src` that cannot be walked writes nothing, and a `dst` inside `src`
copies `src` as it was. Each file is copied by `copyFile`. The first step
that fails stops the copy, returns its error, whose subject is the path it
was copying or creating, and leaves what was already copied. Symbolic links
are followed, as `walkFiles` does.

Each file is a new one, so it gets the permission bits of its source, as
`copyFile` does, and an executable file stays executable. A directory takes
the default mode, not its source's, and neither owner nor times are kept.

```medaka
> mapErr (e => e.kind) (copyTree "stdlib/no-such-copytree-doctest-dir" "/no-such-copytree-doctest-dst")
Err NotFound
```

[Source of `copyTree`](../../stdlib/fs.mdk#L745)

### `errCode`

```
errCode : String -> String
errCode e
```

The error token that opens a `runtime` extern's `Err` text, or `""`
when none does.

A token is the text before the first `": "` when it is an `E` followed by
one or more of `A-Z`, `0-9` and `_`. The functions of this module return an
`IoError`, whose code and kind say the same without this.

```medaka
> errCode "ENOENT: No such file or directory"
"ENOENT"
> errCode "No such file or directory"
""
```

[Source of `errCode`](../../stdlib/fs.mdk#L836)

### `replaceDurably`

```
replaceDurably : String -> String -> String -> <FileRead, FileWrite> Result IoError Unit
replaceDurably staged target content
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Replaces `target` with `content` so that a crash leaves either the
old file or the new one, never a partial write.

The content is written to `staged` at the permission bits `target`
already has, links followed, or at `io.ownerOnlyMode` (`0600`) when
`target` does not exist or its mode cannot be read. The set-user-ID,
set-group-ID and sticky bits are not carried over. `staged` is then
flushed, renamed onto `target`, and the directory that holds `target` is
flushed, in that order. The first step that fails returns its `Err` and
the rest do not run. The mode is set before any byte is written, so
neither the umask nor a leftover `staged` at a wider mode can widen it.

`staged` must be on the same filesystem as `target`. A crash before the
rename leaves `staged` behind, so a caller that stages into a directory
it later lists must remove that residue itself. The directory holding
`staged` is not flushed, and neither is the entry of `target`'s
directory in its own parent; `makeDirAllDurably` covers that.

When `target` is a symbolic link, the rename replaces the link with a
regular file and the file it named is left as it was. To rewrite that
file instead, pass `canonicalizePath target` as `target`.

```medaka
> mapErr (e => e.kind) (replaceDurably "stdlib/no-such-doctest-dir/r.tmp" "stdlib/no-such-doctest-dir/r" "v1")
Err NotFound
```

[Source of `replaceDurably`](../../stdlib/fs.mdk#L883)

### `replaceDurablyBytes`

```
replaceDurablyBytes : String -> String -> Bytes -> <FileRead, FileWrite> Result IoError Unit
replaceDurablyBytes staged target content
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Replaces `target` with the bytes `content`, as `replaceDurably` replaces
it with a string: a crash leaves either the old file or the new one, the
new file has the permission bits `target` already has or `0600` when it is
new, `staged` must be on the same filesystem as `target`, and a `target`
that is a symbolic link is replaced, not written through.

```medaka
> mapErr (e => e.kind) (replaceDurablyBytes "stdlib/no-such-doctest-dir/r.tmp" "stdlib/no-such-doctest-dir/r" (Bytes.encodeUtf8 "v1"))
Err NotFound
```

[Source of `replaceDurablyBytes`](../../stdlib/fs.mdk#L902)

### `makeDirAll`

```
makeDirAll : String -> <FileRead, FileWrite> Result IoError Unit
makeDirAll path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Creates a directory and every missing parent, like `mkdir -p`.

A directory that already exists, or a link to one, is not an error. A path
that holds anything else (a regular file, a dangling link, a link to a file)
is an `io_error.AlreadyExists` error, as `mkdir -p` reports it. A path below
a regular file is a `io_error.NotADirectory` error. A path below a dangling
link is a `io_error.NotFound` error, not the link's
`io_error.AlreadyExists`. The error's subject is `path`.

```medaka
import fs.{makeDirAll, writeFile}
import io_error.{IoError}

savePage : String -> <FileRead, FileWrite> Result IoError Unit
savePage html = do
  makeDirAll "site/docs/intro"
  writeFile "site/docs/intro/index.html" html
```

[Source of `makeDirAll`](../../stdlib/fs.mdk#L969)

### `makeDirAllDurably`

```
makeDirAllDurably : String -> <FileRead, FileWrite> Result IoError Unit
makeDirAllDurably path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Creates a directory and every missing parent, like `makeDirAll`, and
makes each directory it creates durable by flushing that directory's
parent right after creating it.

An existing directory is left alone and nothing is flushed. Anything else
at the path is answered as `makeDirAll` answers it.

Known limit: a directory that already exists is taken to be durable.
That is false for a directory whose creator stopped between creating it
and flushing its parent. A later call finds it present and skips the
flush, so a crash after that can still lose it.

```medaka
> mapErr (e => e.kind) (makeDirAllDurably "/dev/null")
Err AlreadyExists
> mapErr (e => e.kind) (makeDirAllDurably "/dev/null/sub")
Err NotADirectory
```

[Source of `makeDirAllDurably`](../../stdlib/fs.mdk#L1015)

### `walkDir`

```
walkDir : (root : String @FileRead*) -> <FileRead root> Result IoError (List (String @root))
walkDir root
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Every path under a directory, files and subdirectories both, depth
first.

Each result is `root`, a `/` and the path below it, so a root is written
without a trailing `/`. `Err` on the first directory that cannot be read
or entry that cannot be examined. The error's subject is the path that
failed.

The walk reads within the bound the checker knows for `root`. Its row is
`FileRead root` and each result carries that bound, so a program granted
`"src/*"` can call `walkDir "src"` and read what it lists. For a root
written as a literal the bound is the tree under it, whether or not a
signature names it. For a root built from a literal and a text read at
run time, such as `"src/\{name}"`, it is the tree under the part the
checker sees, `src`, so a link from one directory of `src` into another
is followed. The walk is held to that tree as every bounded file call
is. A symbolic link whose target climbs above the tree, even to come
back into it, or is written as an absolute path, is an entry that cannot
be examined (`io_error.NotCapable`), and an entry more than 127
directories below the top of the tree is `io_error.InvalidInput`
(`ENAMETOOLONG`). A root the checker knows no bound for, such as a
`String` read from the arguments, makes the row the whole `FileRead`:
links are followed, and the limit of 127 does not apply.

```medaka
import fs.{walkDir}

main = match walkDir "site"
  Ok paths => each println paths
  Err e => println "could not list site: \{e}"
```

[Source of `walkDir`](../../stdlib/fs.mdk#L1073)

### `walkFiles`

```
walkFiles : (root : String @FileRead*) -> <FileRead root> Result IoError (List (String @root))
walkFiles root
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Every regular file under `root`, in plain string order.

Each result is `root`, a `/` and the path below it; directories are not
listed, and `Ok []` means there are no files. `Err` on the first
directory that cannot be read or entry that cannot be examined. The order
does not depend on the host's `listDir` order, so the result is stable.
Symbolic links are followed through `stat`, as `walkDir` does, so a link
to a directory is walked and a link loop reports an `Err`. An error's
subject is the path that failed.

The row is `FileRead root` and each result carries that bound, as for
`walkDir`, which says which tree a walk is held to and what it refuses
there: a link that leads out of the tree is an `Err`
(`io_error.NotCapable`), and a root with no bound of its own is the whole
label.

A working tree can hold two kinds of entry that cannot be examined. A
dangling link is one, which an editor leaves as a lock file. An entry whose
name is not UTF-8 is the other: no `String` path names it, and its error is
`io_error.InvalidData`, about the name as `listDir` spells it. A tree that
may hold either needs `walkFilesLenient`, which goes on past an entry it
cannot read and does not enter a link to a directory;
`walkFilesLenientSkipping` also skips directories.

```medaka
> mapErr (e => e.kind) (walkFiles "stdlib/no-such-walk-doctest-dir")
Err NotFound
```

[Source of `walkFiles`](../../stdlib/fs.mdk#L1157)

### `walkFilesSkipping`

```
walkFilesSkipping : (String -> <e> Bool) -> (root : String @FileRead*) -> <FileRead root | e> Result IoError (List (String @root))
walkFilesSkipping skip root
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

`walkFiles`, but a directory whose path satisfies `skip` is not entered.

The path the predicate sees is the one `walkFiles` would report for that
directory. `root` itself is never tested, so a predicate that holds for it
still walks it.
An `Err` has the shape `walkFiles` gives it.

`skip` may perform effects of its own. It is asked once for each directory
the walk reaches, in the order the host lists a directory's entries, which
is not the sorted order of the result. The path it is given is a plain
`String`, so a `skip` that reads the directory it is asked about puts the
whole `FileRead` in the walk's row.

```medaka
> mapErr (e => e.kind) (walkFilesSkipping (_ => True) "stdlib/no-such-walk-doctest-dir")
Err NotFound
```

[Source of `walkFilesSkipping`](../../stdlib/fs.mdk#L1177)

### `walkFilesLenient`

```
walkFilesLenient : (root : String @FileRead*) -> <FileRead root> (List (String @root), List IoError)
walkFilesLenient root
```

Types: [`IoError`](io_error.md#ioerror)

`walkFiles` for a tree that may hold entries it cannot read: the regular
files under `root`, and an error for each entry that could not be read.

The files are listed as `walkFiles` lists them, each under `root` and
in the same order. Each error is the one `walkFiles` would have stopped
with, its subject the path that failed, and the errors are in walk order. A
directory that cannot be read, an entry that cannot be examined and a
symbolic link whose target cannot be examined (a dangling link) are each
reported, and the walk goes on; so is an entry whose name is not UTF-8,
as `io_error.InvalidData`. A symbolic link to a file is listed as a
file. A symbolic link to a directory is neither listed nor entered, so a
link that points at its own parent cannot trap the walk. A `root` that
cannot be read gives no files and one error.

The row is `FileRead root` and each file carries that bound, as for
`walkDir`. A link that leads out of the tree the walk is held to, to a
file or to a directory, is one of the errors (`io_error.NotCapable`), not
a file, and so is each other entry `walkDir` says a held walk refuses.

```medaka
> map (e => e.kind) (snd (walkFilesLenient "stdlib/no-such-walk-doctest-dir"))
[NotFound]
```

[Source of `walkFilesLenient`](../../stdlib/fs.mdk#L1292)

### `walkFilesLenientSkipping`

```
walkFilesLenientSkipping : (String -> <e> Bool) -> (root : String @FileRead*) -> <FileRead root | e> (List (String @root), List IoError)
walkFilesLenientSkipping skip root
```

Types: [`IoError`](io_error.md#ioerror)

`walkFilesLenient`, but a directory whose path satisfies `skip` is not
entered, as `walkFilesSkipping` skips one: the predicate sees the path
the walk would report, and `root` itself is never tested. A skipped
directory adds no files and no errors.

```medaka
> map (e => e.kind) (snd (walkFilesLenientSkipping (_ => True) "stdlib/no-such-walk-doctest-dir"))
[NotFound]
```

[Source of `walkFilesLenientSkipping`](../../stdlib/fs.mdk#L1304)

### `walkTree`

```
walkTree : (String -> <e> Bool) -> (root : String @FileRead*) -> <FileRead root | e> (List (String @root, FileKind), List IoError)
walkTree keep root
```

Types: [`FileKind`](#filekind), [`IoError`](io_error.md#ioerror)

Every entry under `root` with its `FileKind`, and an error for each part
of the tree that could not be read.

The entries come in the order `walkFilesLenient` lists files: sorted as
`walkFiles` sorts, a directory ahead of its contents, each path `root`, a
`/` and the path below it. `root` itself is not listed. A kind is judged as
`entryKind` judges
it, without following a link. A directory is listed and then entered. A
symbolic link is listed and never followed, whatever it points at, so a
dangling link is a listed `SymbolicLink`, not a problem, and a link to its
own parent cannot trap the walk.

`keep` sees each entry's path before the entry is examined, and
`root` is never tested. An entry that `keep` refuses is not listed, not
examined and not entered, and it adds no problem. `keep` may perform
effects of its own, and is asked once for each entry, in the order the host
lists a directory's entries.

An error is an entry that could not be examined, a directory that could not
be read, or a `root` that cannot be read, which gives no entries and one
error. Its subject is the path as the walk spelled it. An entry
whose name is not UTF-8 is `io_error.InvalidData`. The errors are in walk
order.

The row is `FileRead root` and each path carries that bound, as for
`walkDir`. No link is followed, so a link that leads out of the tree the
walk is held to is listed like any other. An entry deeper than a held
walk goes is one of the errors.

```medaka
> fst (walkTree (_ => True) "stdlib/no-such-walk-doctest-dir")
[]
> map (e => (e.subject, e.kind)) (snd (walkTree (_ => True) "stdlib/no-such-walk-doctest-dir"))
[(Some "stdlib/no-such-walk-doctest-dir", NotFound)]
```

[Source of `walkTree`](../../stdlib/fs.mdk#L1397)

### `removeTree`

```
removeTree : String -> <FileRead, FileWrite> Result IoError Unit
removeTree path
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Removes a file, a symbolic link, or a directory with everything under it.

A symbolic link is removed and never followed, so what it points at stays.
A directory the owner cannot read or search is given owner access first, so
a tree that holds one is still removed. `Ok ()` when the path does not
exist, as for `rm -rf`, and an entry that another process removes during
the walk is removed. An error is about the entry that failed, as for
`walkFiles`, and the entries not yet reached stay. An entry whose name is
not UTF-8 has no path a `String` can spell, so it stays, and the error
(`io_error.InvalidData`) is about the name as `listDir` reads it.

The path must be absolute and name something below `/`: `""`, `"/"`, a
relative path and a path with a `.` or `..` component are refused as
`io_error.InvalidInput`, and nothing is touched.

```medaka
> mapErr display (removeTree "")
Err "removeTree: the path is empty"
> mapErr display (removeTree "/")
Err "removeTree: refusing the root directory"
> mapErr display (removeTree "tmp/x")
Err "removeTree: tmp/x is not an absolute path"
> mapErr display (removeTree "/tmp/../x")
Err "removeTree: /tmp/../x has a . or .. component"
> removeTree "/tmp/medaka-doctest-no-such-tree"
Ok ()
```

[Source of `removeTree`](../../stdlib/fs.mdk#L1468)

### `withTempDir`

```
withTempDir : String -> (String -> <e> a) -> <FileRead, FileWrite | e> Result IoError a
withTempDir prefix body
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

Runs `body` with the path of a new, empty directory, removes the directory
and everything `body` left in it, and returns what `body` returned.

The directory is made as `makeTempDir` makes it, with a name that starts
with `prefix`, and is removed as `removeTree` removes a tree, so a link in
it is removed and not followed. The result is `Err` when the directory
cannot be made or cannot be removed. A `body` that returns an `Err` of its
own still has its directory removed, and the `Err` is the `Ok` value.

```medaka
> withTempDir "medaka-doctest-" (dir => startsWith "/" dir)
Ok True
> withTempDir "medaka-doctest-" (dir => fileExists dir)
Ok True
```

[Source of `withTempDir`](../../stdlib/fs.mdk#L1555)

### `glob`

```
glob : String -> <FileRead> Result IoError (List String)
glob pattern
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror)

The files whose paths match the glob `pattern`, in plain string order.

The pattern is read as by `path.matchGlob`. The walk starts at the
longest directory prefix of the pattern that has no `*` or `?`, and a
result reads as the pattern does: `*.mdk` finds `a.mdk`, not `./a.mdk`.
A pattern with no wildcard names one path, which is returned when it is a
file and is otherwise `Ok []`. A prefix directory that is missing or
cannot be read is an `Err` naming it, unlike Python's `glob`, which returns
`[]`. Unless the pattern has a `**` segment the walk goes no deeper than
the pattern's segments, so entries below that depth are never examined.

A pattern ending in `/` finds directories instead of files, each reported
with a trailing `/` as Python does, and the prefix directory itself is
included when the pattern matches it, so `src/**/` finds `src/`. `*`
and `?` match dot names, but `**` does not pass through a dot directory
and the walk does not enter one the pattern cannot reach; a literal
segment such as `.git` does. The result is what `path.matchGlob` accepts
among all the files (or directories) under the prefix.

```medaka
> mapErr (e => e.kind) (glob "stdlib/no-such-glob-doctest-dir/*.mdk")
Err NotFound
> glob "no-such-glob-doctest-file"
Ok []
```

[Source of `glob`](../../stdlib/fs.mdk#L1588)

### `fixtureFiles`

```
fixtureFiles : String -> <FileRead> Result String (List String)
fixtureFiles root
```

Types: [`Result`](core.md#result)

Every regular file under `root`, depth first, at every level, or `Err`
when there are none.

`walkDir` with directories filtered out; `fixtureFilesIn` is the one that
does not recurse. A directory that reads cleanly but holds no files is an
`Err`, so a test that iterates over a fixture directory cannot pass by
iterating over nothing. Every result is a path under `root`.

```medaka
> map (elem "stdlib/json/decoder.mdk") (fixtureFiles "stdlib/json")
Ok True
> fixtureFiles "no-such-dir"
Err "ENOENT: no-such-dir: No such file or directory"
```

[Source of `fixtureFiles`](../../stdlib/fs.mdk#L1697)

### `fixtureFilesIn`

```
fixtureFilesIn : String -> <FileRead> Result String (List String)
fixtureFilesIn root
```

Types: [`Result`](core.md#result)

The regular files directly in `root`, in plain string order, or `Err`
when there are none.

Not recursive: a subdirectory and what it holds are left out, and
`fixtureFiles` is the one that recurses. A directory that reads cleanly but
holds no files is an `Err`, as for `fixtureFiles`. Every result is `root`
joined with a file's name.

```medaka
> fixtureFilesIn "stdlib/no-such-fixture-doctest-dir"
Err "ENOENT: stdlib/no-such-fixture-doctest-dir: No such file or directory"
```

[Source of `fixtureFilesIn`](../../stdlib/fs.mdk#L1724)

### `fixtureDirs`

```
fixtureDirs : String -> <FileRead> Result String (List String)
fixtureDirs root
```

Types: [`Result`](core.md#result)

Every top-level subdirectory of `root`, or `Err` when there are none.

Not recursive. For a corpus where each fixture is a whole directory
rather than a single file; `fixtureFiles` filters directories out. A
directory with no subdirectories is an `Err`, as for `fixtureFiles`.
Every result is a path under `root`.

```medaka
> map (elem "stdlib/json") (fixtureDirs "stdlib")
Ok True
> fixtureDirs "no-such-dir"
Err "ENOENT: no-such-dir: No such file or directory"
```

[Source of `fixtureDirs`](../../stdlib/fs.mdk#L1748)

### `expectUnitCount`

```
expectUnitCount : Int -> List a -> Result String Unit
expectUnitCount want units
```

Types: [`Result`](core.md#result)

`Ok` when `units` has exactly `want` elements, otherwise an `Err`
naming both counts.

A floor for a corpus with no roster to check against: it catches a
corpus that grew or shrank, but not which unit changed. When a roster
exists, `test_process.unrosteredUnits` and `test_process.missingUnits`
say which.

```medaka
> expectUnitCount 2 ["a", "b"]
Ok ()
> expectUnitCount 3 ["a", "b"]
Err "expected 3 units, found 2"
```

[Source of `expectUnitCount`](../../stdlib/fs.mdk#L1769)

