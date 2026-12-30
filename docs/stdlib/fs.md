# fs

Files and directories: reading, writing, listing, walking and removing
them.

`readFile`, `readFileBytes`, `writeFile`, `writeFileBytes`, `appendFile`,
`listDir`, `makeDir`, `removeFile`, `removeDir`, `rename`, `renameLink`,
`canonicalizePath`, `readLink`, `createSymlink`, `fileMode`, `setFileMode`,
`setModifiedTime` and `fsync` are the file primitives with a typed error.
A primitive of the same name is in scope without an import and returns
`Result String a`; a name imported from this module, or written with the
module's qualifier, is the typed one. `fileExists`, `pathEntryExists`,
`statFile` and `isSymlink` are primitives only. This module also has a
`FileStat` record over `statFile`'s tuple, `FileKind` and `entryKind` for
what an entry is, and the composed operations `createNew`, `copyFile`,
`editFile`, `editFiles`, `replaceDurably`, `replaceDurablyBytes`, `makeDirAll`,
`makeDirAllDurably`, `walkDir`, `walkFiles`, `walkFilesSkipping`,
`walkFilesLenient`,
`walkFilesLenientSkipping`, `walkTree`, `glob`, `copyTree`, `removeTree`,
`withTempDir`, `isDir`, `isFile`, `fileSize`, and `findProgram`, with a few
helpers for tests that walk a directory of fixtures: `fixtureFiles`
(recursive), `fixtureFilesIn` (one level), and `fixtureDirs`.

`readLines` reads a file as a list of lines, and `writeFilePrivate` writes
a file that only its owner may read or write.

`listDir` returns a directory's names in no particular order. `walkFiles`,
`glob` and `fixtureFilesIn` list theirs in plain string order.

Every operation of this module returns `Result IoError a`. An
`io_error.IoError` carries a kind to branch on (`io_error.NotFound`,
`io_error.AlreadyExists`, …), the host's code (`"ENOENT"`), the path the
failure is about as its subject, and the host's message; `display` renders
it as `<path>: <message>`. A failed `copyFile` is about the source until it
has been read and the destination after.

The primitives return `Result String a`, with the host's text in `Err`.
That text opens with the error token and names the path next: `"ENOENT:
<path>: No such file or directory"`. `errCode` reads the token, and
`io_error.fromHostTextAt` reads the whole text as an `IoError`. A failed
`rename` names its first path.

A path that holds a NUL is refused as `io_error.InvalidInput` (`"EINVAL: …"`
from a primitive) before any grant is judged or any file is touched, and
`fileExists` answers `False`.

`medaka run`, `medaka repl`, `medaka test` and a built program touch the
real filesystem. Only `medaka test --engines eval` and `medaka repl --engine
eval` do not bind the file primitives, so a doctest that reaches one is
rejected there; see [ENGINES](ENGINES.md) for every engine.

## Files and directories

### `readFile`

```
readFile : (path : String) -> <FileRead path> Result IoError String
readFile path
```

The contents of a file as a string, or `Err` when it cannot be read.

A file that is not valid UTF-8 is an `Err`; read it with `readFileBytes`.

```medaka
> mapErr (e => e.kind) (readFile "stdlib/no-such-entry-doctest")
Err NotFound
> mapErr (e => e.subject) (readFile "stdlib/no-such-entry-doctest")
Err (Some "stdlib/no-such-entry-doctest")
```

### `readFileBytes`

```
readFileBytes : (path : String) -> <FileRead path> Result IoError Bytes
readFileBytes path
```

The contents of a file as bytes, or `Err` when it cannot be read.

```medaka
> mapErr (e => e.kind) (readFileBytes "stdlib/no-such-entry-doctest")
Err NotFound
```

### `readLines`

```
readLines : (path : String) -> <FileRead path> Result IoError (List String)
readLines path
```

The lines of a file, or `Err` when the file cannot be read.

Lines are split on `\n`, with a `\r` before it removed. A trailing
newline does not produce a final empty line. `string.splitLines` reads
text already in hand, such as `readAll ()`, the same way.

```medaka
> mapErr (e => e.kind) (readLines "stdlib/no-such-entry-doctest")
Err NotFound
```

### `writeFilePrivate`

```
writeFilePrivate : (path : String) -> String -> <FileWrite path> Result IoError Unit
```

See [file modes and private writes](file_mode.md).

### `writeFile`

```
writeFile : (path : String) -> String -> <FileWrite path> Result IoError Unit
writeFile path text
```

Writes a string to a file, replacing any existing contents.

The file is made when it does not exist; its directory is not. The write
is not atomic: use `replaceDurably` where a reader must never see half of
it.

### `writeFileBytes`

```
writeFileBytes : (path : String) -> Bytes -> <FileWrite path> Result IoError Unit
writeFileBytes path content
```

Writes bytes to a file, replacing any existing contents.

The file is made when it does not exist; its directory is not.

### `appendFile`

```
appendFile : (path : String) -> String -> <FileWrite path> Result IoError Unit
appendFile path text
```

Appends a string to a file, making the file when it does not exist.

### `listDir`

```
listDir : (path : String) -> <FileRead path> Result IoError (List String)
listDir path
```

The names of the entries in a directory, in no particular order.

The names are bare, without the directory in front. A name whose bytes are
not valid UTF-8 reads with U+FFFD in their place, so it may not open the
entry it came from. Sort the names, or walk with `walkFiles`, for a stable
order.

```medaka
> mapErr (e => e.kind) (listDir "stdlib/fs.mdk")
Err NotADirectory
```

### `makeDir`

```
makeDir : (path : String) -> <FileWrite path> Result IoError Unit
makeDir path
```

Makes a directory.

The parent must exist, and a path that exists already is an `Err` of kind
`io_error.AlreadyExists`. `makeDirAll` makes the parents too and accepts a
directory that is already there.

### `removeFile`

```
removeFile : (path : String) -> <FileWrite path> Result IoError Unit
removeFile path
```

Deletes a file.

A directory is an `Err`: `removeDir` deletes an empty one and `removeTree`
a whole tree.

### `removeDir`

```
removeDir : (path : String) -> <FileWrite path> Result IoError Unit
removeDir path
```

Deletes an empty directory.

A directory that still has entries is an `Err` of kind
`io_error.DirectoryNotEmpty`; `removeTree` deletes one with its contents.

### `rename`

```
rename : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst> Result IoError Unit
rename src dst
```

Moves or renames a path, replacing a file that is already at the
destination.

A source that is a symbolic link is refused, with an `Err` of kind
`io_error.NotCapable`: moving a link changes what a name resolves to, and
`renameLink` does that. A failure is about the source path, and a
destination that the granted authority refuses is about the destination.

### `renameLink`

```
renameLink : (src : String) -> (dst : String) -> <FileWrite src, FileWrite dst, FileLink> Result IoError Unit
renameLink src dst
```

Moves or renames a symbolic link, replacing a file that is already at
the destination.

The text the link holds is not read or changed, so a relative target is
read against the link's new directory. A source that is not a link is an
`Err` of kind `io_error.InvalidInput`. A failure is about the source
path, and a destination that the granted authority refuses is about the
destination.

### `canonicalizePath`

```
canonicalizePath : (path : String) -> <FileRead path> Result IoError String
canonicalizePath path
```

The absolute path with `.`, `..` and symbolic links resolved.

The path must exist: a missing one is an `Err` of kind `io_error.NotFound`.

```medaka
> mapErr (e => e.kind) (canonicalizePath "stdlib/no-such-entry-doctest")
Err NotFound
```

### `readLink`

```
readLink : (path : String) -> <FileRead path> Result IoError String
readLink path
```

The text a symbolic link holds, as it was stored.

A relative target stays relative and is not resolved. A path that is not a
link is an `Err` of kind `io_error.InvalidInput`.

```medaka
> mapErr (e => e.kind) (readLink "stdlib/fs.mdk")
Err InvalidInput
```

### `createSymlink`

```
createSymlink : (target : String) -> (path : String) -> <FileWrite path, FileLink> Result IoError Unit
createSymlink target path
```

Makes `path` a symbolic link that holds `target`.

The target is stored as written and need not exist. Nothing is replaced: a
`path` that exists, of any kind, is an `Err` of kind
`io_error.AlreadyExists`.

### `fileMode`

```
fileMode : (path : String) -> <FileRead path> Result IoError Int
fileMode path
```

A path's permission bits, `0` to `4095`.

`0o600` is `rw-------`. A symbolic link is followed.

### `setFileMode`

```
setFileMode : (path : String) -> Int -> <FileWrite path> Result IoError Unit
setFileMode path mode
```

Sets a path's permission bits.

The mode must lie in `0` to `4095`: `0o755` is `rwxr-xr-x`. A symbolic
link is not followed.

### `setModifiedTime`

```
setModifiedTime : (path : String) -> Float -> <FileWrite path> Result IoError Unit
setModifiedTime path seconds
```

Sets a file's modification time, in seconds since the Unix epoch.

The access time is set to the same instant, and a symbolic link is
followed. A time that is negative or not finite is an `Err`.

### `fsync`

```
fsync : (path : String) -> <FileWrite path> Result IoError Unit
fsync path
```

Flushes a file's or a directory's contents to durable storage.

A `rename` is durable once its containing directory is flushed.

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

### `stat`

```
stat : (path : String) -> <FileRead path> Result IoError FileStat
stat p
```

The metadata of a path as a `FileStat`, or `Err` when the path cannot
be examined, for instance because it does not exist.

### `isDir`

```
isDir : (path : String) -> <FileRead path> Result IoError Bool
isDir p
```

Whether a path is a directory, or `Err` when the path cannot be
examined, for instance because it does not exist: `fileExists` asks
that.

### `isFile`

```
isFile : (path : String) -> <FileRead path> Result IoError Bool
isFile p
```

Whether a path is a regular file, or `Err` when the path cannot be
examined, for instance because it does not exist: `fileExists` asks
that.

### `fileSize`

```
fileSize : (path : String) -> <FileRead path> Result IoError Int
fileSize p
```

The size of a file in bytes.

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

### `entryKind`

```
entryKind : (path : String) -> <FileRead path> Result IoError FileKind
entryKind path
```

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

## Programs

### `findProgram`

```
findProgram : String -> <Env, FileRead> Option String
findProgram name
```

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

## Operations

### `createNew`

```
createNew : (path : String) -> <FileWrite path> Result IoError Bool
createNew path
```

Creates an empty file at `path` only if nothing is there yet: `Ok True`
when this call created it, `Ok False` when the path already existed, file
or not. Of several programs creating the same path at once, exactly one
gets `Ok True`, so the file can serve as a lock or as the claim on a job.
The new file is readable and writable by its owner only (`0600`).

`Err` is a failure other than an existing path, such as a missing parent
directory.

### `copyFile`

```
copyFile : (src : String) -> (dst : String) -> <FileRead src, FileWrite dst> Result IoError Unit
copyFile src dst
```

Copies the bytes of `src` to `dst`, replacing any existing `dst`.

A `dst` that did not exist gets the permission bits of `src`, so a script
that is executable stays executable. An existing `dst` keeps the mode it
had. Nothing else is kept: the owner, the group and the times of the copy
are those of a new file. On Wasm a new `dst` takes the default mode.

A read failure leaves the destination untouched, even when the paths
refer to the same file. Native programs, the evaluator, and the VM copy
in fixed-size chunks and need temporary disk space for the source bytes.
Wasm reads the whole source into memory before writing.

### `editFile`

```
editFile : (path : String) -> (String -> <e> Result String String) -> <FileRead path, FileWrite path | e> Result IoError Unit
editFile path f
```

Rewrites the file at `path` with the result of `f` applied to its text.

`Err` from `f` writes nothing and is returned as an `io_error.InvalidData`
error about `path` whose message is `f`'s text. The file is written only
when the new text differs from what was read, so an unchanged edit leaves
the modification time alone. The write is a plain `writeFile`, not a durable
replace.

`f` may perform effects of its own. It runs once, after the file is read.

### `editFiles`

```
editFiles : List (String, String -> <e> Result String String) -> <FileRead, FileWrite | e> Result IoError Unit
editFiles edits
```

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

### `copyTree`

```
copyTree : String -> String -> <FileRead, FileWrite> Result IoError Unit
copyTree src dst
```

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

### `replaceDurably`

```
replaceDurably : String -> String -> String -> <FileRead, FileWrite> Result IoError Unit
replaceDurably staged target content
```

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

### `replaceDurablyBytes`

```
replaceDurablyBytes : String -> String -> Bytes -> <FileRead, FileWrite> Result IoError Unit
replaceDurablyBytes staged target content
```

Replaces `target` with the bytes `content`, as `replaceDurably` replaces
it with a string: a crash leaves either the old file or the new one, the
new file has the permission bits `target` already has or `0600` when it is
new, `staged` must be on the same filesystem as `target`, and a `target`
that is a symbolic link is replaced, not written through.

```medaka
> mapErr (e => e.kind) (replaceDurablyBytes "stdlib/no-such-doctest-dir/r.tmp" "stdlib/no-such-doctest-dir/r" (Bytes.encodeUtf8 "v1"))
Err NotFound
```

### `makeDirAll`

```
makeDirAll : String -> <FileRead, FileWrite> Result IoError Unit
makeDirAll path
```

Creates a directory and every missing parent, like `mkdir -p`.

A directory that already exists, or a link to one, is not an error. A path
that holds anything else (a regular file, a dangling link, a link to a file)
is an `io_error.AlreadyExists` error, as `mkdir -p` reports it. A path below
a regular file is a `io_error.NotADirectory` error. A path below a dangling
link is a `io_error.NotFound` error, not the link's
`io_error.AlreadyExists`. The error's subject is `path`.

### `makeDirAllDurably`

```
makeDirAllDurably : String -> <FileRead, FileWrite> Result IoError Unit
makeDirAllDurably path
```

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

### `walkDir`

```
walkDir : (root : String @FileRead*) -> <FileRead root> Result IoError (List (String @root))
walkDir root
```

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

### `walkFiles`

```
walkFiles : (root : String @FileRead*) -> <FileRead root> Result IoError (List (String @root))
walkFiles root
```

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

### `walkFilesSkipping`

```
walkFilesSkipping : (String -> <e> Bool) -> (root : String @FileRead*) -> <FileRead root | e> Result IoError (List (String @root))
walkFilesSkipping skip root
```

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

### `walkFilesLenient`

```
walkFilesLenient : (root : String @FileRead*) -> <FileRead root> (List (String @root), List IoError)
walkFilesLenient root
```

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

### `walkFilesLenientSkipping`

```
walkFilesLenientSkipping : (String -> <e> Bool) -> (root : String @FileRead*) -> <FileRead root | e> (List (String @root), List IoError)
walkFilesLenientSkipping skip root
```

`walkFilesLenient`, but a directory whose path satisfies `skip` is not
entered, as `walkFilesSkipping` skips one: the predicate sees the path
the walk would report, and `root` itself is never tested. A skipped
directory adds no files and no errors.

```medaka
> map (e => e.kind) (snd (walkFilesLenientSkipping (_ => True) "stdlib/no-such-walk-doctest-dir"))
[NotFound]
```

### `walkTree`

```
walkTree : (String -> <e> Bool) -> (root : String @FileRead*) -> <FileRead root | e> (List (String @root, FileKind), List IoError)
walkTree keep root
```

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

### `removeTree`

```
removeTree : String -> <FileRead, FileWrite> Result IoError Unit
removeTree path
```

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

### `withTempDir`

```
withTempDir : String -> (String -> <e> a) -> <FileRead, FileWrite | e> Result IoError a
withTempDir prefix body
```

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

### `glob`

```
glob : String -> <FileRead> Result IoError (List String)
glob pattern
```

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

### `fixtureFiles`

```
fixtureFiles : String -> <FileRead> Result String (List String)
fixtureFiles root
```

Every regular file under `root`, depth first, at every level, or `Err`
when there are none.

`walkDir` with directories filtered out; `fixtureFilesIn` is the one that
does not recurse. A directory that reads cleanly but holds no files is an
`Err`, so a test that iterates over a fixture directory cannot pass by
iterating over nothing. Every result is a path under `root`.

```medaka
> fixtureFiles "stdlib/no-such-fixture-doctest-dir"
Err "ENOENT: stdlib/no-such-fixture-doctest-dir: No such file or directory"
> map (all (contains "/effect_set_fixtures/")) (fixtureFiles "test/effect_set_fixtures")
Ok True
```

### `fixtureFilesIn`

```
fixtureFilesIn : String -> <FileRead> Result String (List String)
fixtureFilesIn root
```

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

### `fixtureDirs`

```
fixtureDirs : String -> <FileRead> Result String (List String)
fixtureDirs root
```

Every top-level subdirectory of `root`, or `Err` when there are none.

Not recursive. For a corpus where each fixture is a whole directory
rather than a single file; `fixtureFiles` filters directories out. A
directory with no subdirectories is an `Err`, as for `fixtureFiles`.
Every result is a path under `root`.

```medaka
> fixtureDirs "stdlib/no-such-fixture-doctest-dir"
Err "ENOENT: stdlib/no-such-fixture-doctest-dir: No such file or directory"
> map (all (contains "/import_order_fixtures/")) (fixtureDirs "test/import_order_fixtures")
Ok True
```

### `expectUnitCount`

```
expectUnitCount : Int -> List a -> Result String Unit
expectUnitCount want units
```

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

