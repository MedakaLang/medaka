# fs

Filesystem helpers built on the host file primitives.

The primitives are in scope without an import: `readFile`, `writeFile`,
`appendFile`, `readFileBytes`, `writeFileBytes`, `fileExists`, `listDir`,
`makeDir`, `removeFile`, `rename`, `removeDir`, `statFile`, and
`canonicalizePath`, and for links, permission bits and file times
`isSymlink`, `readLink`, `createSymlink`, `pathEntryExists`, `fileMode`,
`setFileMode` and `setModifiedTime`. This module adds a `FileStat` record over
`statFile`'s tuple, `FileKind` and `entryKind` for what an entry is, and
the composed operations `createNew`, `copyFile`, `editFile`,
`replaceDurably`, `replaceDurablyBytes`, `mkdirAll`, `mkdirAllDurably`, `walkDir`, `walkFiles`,
`walkFilesSkipping`, `walkFilesLenient`, `walkFilesLenientSkipping`,
`walkTree` with its `WalkProblem`, `glob`, `copyTree`, `removeTree`, `withTempDir`, `isDir`, `isFile`, `fileSize`, and `findProgram`, with a few
helpers for tests that walk a directory of fixtures: `fixtureFiles`
(recursive), `fixtureFilesIn` (one level), and `fixtureDirs`.

`listDir` returns a directory's names in no particular order. `walkFiles`,
`glob` and `fixtureFilesIn` list theirs in plain string order.

Every operation returns `Result String a`, with the host's error message
in `Err`. A message may open with an error token, `E` and then upper-case
letters, digits or `_`, followed by `": "`, as in `"ENOENT: …"`; `errCode`
reads it. An operation on a path names it in its message, and the token
stays first: `"ENOENT: <path>: No such file or directory"`. That holds for
the primitives (`readFile`, `listDir`, `rename`, …) as for the operations
built on them. A failed `rename` names its first path, and a failed
`copyFile` the source until it has been read and the destination after.

A path that holds a NUL is refused with `Err "EINVAL: …"` before any grant is
judged or any file is touched, and `fileExists` answers `False`.

`medaka run`, `medaka repl`, `medaka test` and a built program touch the real
filesystem. Only `medaka test --engines eval` and `medaka repl --engine eval`
do not bind the file primitives, so a doctest that reaches one is rejected there; see
[ENGINES](ENGINES.md) for every engine.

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
stat : (path : String) -> <FileRead path> Result String FileStat
stat p
```

The metadata of a path as a `FileStat`, or `Err` when the path cannot
be examined, for instance because it does not exist.

### `isDir`

```
isDir : (path : String) -> <FileRead path> Result String Bool
isDir p
```

Whether a path is a directory, or `Err` when the path cannot be
examined, for instance because it does not exist.

### `isFile`

```
isFile : (path : String) -> <FileRead path> Result String Bool
isFile p
```

Whether a path is a regular file, or `Err` when the path cannot be
examined, for instance because it does not exist.

### `fileSize`

```
fileSize : (path : String) -> <FileRead path> Result String Int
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
entryKind : (path : String) -> <FileRead path> Result String FileKind
entryKind path
```

The kind of the entry at a path, judged without following a symbolic
link: a link is a `SymbolicLink` whatever it points at, a dangling one and
a link to a directory included.

A path that cannot be examined is the `Err` of the host, for a missing one
`"ENOENT: …"`. Use it to branch on all four kinds with one call; when only
links matter, `isSymlink` alone is enough.

```medaka
> entryKind "stdlib"
Ok Directory
> entryKind "stdlib/fs.mdk"
Ok RegularFile
> entryKind "stdlib/no-such-entry-doctest"
Err "ENOENT: stdlib/no-such-entry-doctest: No such file or directory"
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

On most hosts `findProgram "sh"` is `Some "/usr/bin/sh"` or `Some "/bin/sh"`.

## Operations

### `createNew`

```
createNew : (path : String) -> <FileWrite path> Result String Bool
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
copyFile : (src : String) -> (dst : String) -> <FileRead src, FileWrite dst> Result String Unit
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
editFile : (path : String) -> (String -> Result String String) -> <FileRead path, FileWrite path> Result String Unit
editFile path f
```

Rewrites the file at `path` with the result of `f` applied to its text.

`Err` from `f` writes nothing and is returned as `Err "<path>: <e>"`,
whatever `e` begins with. A failure to read or to write is `Err
"<TOKEN>: <path>: <message>"`, or `Err "<path>: <message>"` when the host
text has no token. The file is written only when the new text differs
from what was read, so an unchanged edit leaves the modification time
alone. The write is a plain `writeFile`, not a durable replace.

### `copyTree`

```
copyTree : String -> String -> <FileRead, FileWrite> Result String Unit
copyTree src dst
```

Copies the directory `src` to a new directory `dst`, every regular file
and every directory under it, empty ones included. Other entries (named
pipes, sockets, devices) are left out.

An empty `src` or `dst` is `Err "ENOENT: copyTree: empty path"` and nothing
is written. `dst` must not exist, of any kind, a dangling symbolic link
included: if it does the result is `Err "EEXIST: <dst>: already exists"`
and nothing is written. A `src` that is a file is
`Err "ENOTDIR: <src>: not a directory"`, and one that cannot be examined
is `Err "<TOKEN>: <src>: <message>"`. The missing parents of `dst` are
created, as by `mkdirAll`. All of `src` is listed before the first write,
so a `src` that cannot be walked writes nothing, and a `dst` inside `src`
copies `src` as it was. Each file is copied by `copyFile`. The first step
that fails stops the copy, returns its `Err` naming the path it was
copying or creating as `"<TOKEN>: <path>: <message>"` (`"<path>:
<message>"` when the host text has no token), and leaves what was already
copied. Symbolic links are followed, as `walkFiles` does.

Each file is a new one, so it gets the permission bits of its source, as
`copyFile` does, and an executable file stays executable. A directory takes
the default mode, not its source's, and neither owner nor times are kept.

```medaka
> copyTree "stdlib/no-such-copytree-doctest-dir" "/no-such-copytree-doctest-dst"
Err "ENOENT: stdlib/no-such-copytree-doctest-dir: No such file or directory"
```

### `errCode`

```
errCode : String -> String
errCode e
```

The error token that opens `e`, or `""` when none does.

A token is the text before the first `": "` when it is an `E` followed by
one or more of `A-Z`, `0-9` and `_`. A message from outside this library
that happens to begin with such a word is read as a token too.

```medaka
> errCode "ENOENT: No such file or directory"
"ENOENT"
> errCode "No such file or directory"
""
```

### `replaceDurably`

```
replaceDurably : String -> String -> String -> <FileRead, FileWrite> Result String Unit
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
directory in its own parent; `mkdirAllDurably` covers that.

When `target` is a symbolic link, the rename replaces the link with a
regular file and the file it named is left as it was. To rewrite that
file instead, pass `canonicalizePath target` as `target`.

```medaka
> replaceDurably "stdlib/no-such-doctest-dir/r.tmp" "stdlib/no-such-doctest-dir/r" "v1"
Err "ENOENT: stdlib/no-such-doctest-dir/r.tmp: No such file or directory"
```

### `replaceDurablyBytes`

```
replaceDurablyBytes : String -> String -> Array Int -> <FileRead, FileWrite> Result String Unit
replaceDurablyBytes staged target content
```

Replaces `target` with the bytes `content`, `0` to `255` each, as
`replaceDurably` replaces it with a string: a crash leaves either the old
file or the new one, the new file has the permission bits `target` already
has or `0600` when it is new, `staged` must be on the same filesystem as
`target`, and a `target` that is a symbolic link is replaced, not written
through.

```medaka
> replaceDurablyBytes "stdlib/no-such-doctest-dir/r.tmp" "stdlib/no-such-doctest-dir/r" [|118, 49|]
Err "ENOENT: stdlib/no-such-doctest-dir/r.tmp: No such file or directory"
```

### `mkdirAll`

```
mkdirAll : String -> <FileRead, FileWrite> Result String Unit
mkdirAll path
```

Creates a directory and every missing parent, like `mkdir -p`.

A directory that already exists, or a link to one, is not an error. A
path that holds anything else (a regular file, a dangling link, a link to
a file) is an `Err` carrying the host's `EEXIST` text, as `mkdir -p`
reports it. A path below a regular file is an `ENOTDIR` `Err`. A path
below a dangling link is an `ENOENT` `Err`, not the link's `EEXIST`. The
`Err` names `path`, as `"<TOKEN>: <path>: <message>"`.

### `mkdirAllDurably`

```
mkdirAllDurably : String -> <FileRead, FileWrite> Result String Unit
mkdirAllDurably path
```

Creates a directory and every missing parent, like `mkdirAll`, and
makes each directory it creates durable by flushing that directory's
parent right after creating it.

An existing directory is left alone and nothing is flushed. Anything else
at the path is answered as `mkdirAll` answers it.

Known limit: a directory that already exists is taken to be durable.
That is false for a directory whose creator stopped between creating it
and flushing its parent. A later call finds it present and skips the
flush, so a crash after that can still lose it.

```medaka
> mkdirAllDurably "/dev/null"
Err "EEXIST: /dev/null: File exists"
> mkdirAllDurably "/dev/null/sub"
Err "ENOTDIR: /dev/null/sub: Not a directory"
```

### `walkDir`

```
walkDir : String -> <FileRead> Result String (List String)
walkDir root
```

Every path under a directory, files and subdirectories both, depth
first.

Each result is the full path, joined onto `root`. `Err` on the first
directory that cannot be read or entry that cannot be examined. The `Err`
names the path that failed, as `"<TOKEN>: <path>: <message>"`, or
`"<path>: <message>"` when the host text has no token.

### `walkFiles`

```
walkFiles : String -> <FileRead> Result String (List String)
walkFiles root
```

Every regular file under `root`, in plain string order.

Each result is the full path, joined onto `root`; directories are not
listed, and `Ok []` means there are no files. `Err` on the first
directory that cannot be read or entry that cannot be examined. The order
does not depend on the host's `listDir` order, so the result is stable.
Symbolic links are followed through `stat`, as `walkDir` does, so a link
to a directory is walked and a link loop reports an `Err`. An `Err` names
the path that failed, as `"<TOKEN>: <path>: <message>"`, or
`"<path>: <message>"` when the host text has no token.

A working tree can hold two kinds of entry that cannot be examined. A
dangling link is one, which an editor leaves as a lock file. An entry whose name
is not UTF-8 is the other: no `String` path names it, and its `Err` is
`EILSEQ`, naming it as `listDir` spells it. A tree that may hold either
needs `walkFilesLenient`, which goes on past an entry it cannot read and
does not enter a link to a directory;
`walkFilesLenientSkipping` also skips directories.

```medaka
> walkFiles "stdlib/no-such-walk-doctest-dir"
Err "ENOENT: stdlib/no-such-walk-doctest-dir: No such file or directory"
```

### `walkFilesSkipping`

```
walkFilesSkipping : (String -> Bool) -> String -> <FileRead> Result String (List String)
walkFilesSkipping skip root
```

`walkFiles`, but a directory whose path satisfies `skip` is not entered.

The path the predicate sees is the one `walkFiles` would report for that
directory, joined onto `root`. `root` itself is never tested, so a
predicate that holds for it still walks it.
An `Err` has the shape `walkFiles` gives it.

```medaka
> walkFilesSkipping (_ => True) "stdlib/no-such-walk-doctest-dir"
Err "ENOENT: stdlib/no-such-walk-doctest-dir: No such file or directory"
```

### `walkFilesLenient`

```
walkFilesLenient : String -> <FileRead> (List String, List String)
walkFilesLenient root
```

`walkFiles` for a tree that may hold entries it cannot read: the regular
files under `root`, and a message for each entry that could not be read.

The files are listed as `walkFiles` lists them, each joined onto `root` and
in the same order. A message has the shape of a `walkFiles` `Err`,
`"<TOKEN>: <path>: <message>"`, and the messages are in walk order. A
directory that cannot be read, an entry that cannot be examined and a
symbolic link whose target cannot be examined (a dangling link) are each
reported, and the walk goes on; so is an entry whose name is not UTF-8,
as `EILSEQ`. A symbolic link to a file is listed as a
file. A symbolic link to a directory is neither listed nor entered, so a
link that points at its own parent cannot trap the walk. A `root` that
cannot be read gives no files and one message.

```medaka
> walkFilesLenient "stdlib/no-such-walk-doctest-dir"
([], ["ENOENT: stdlib/no-such-walk-doctest-dir: No such file or directory"])
```

### `walkFilesLenientSkipping`

```
walkFilesLenientSkipping : (String -> Bool) -> String -> <FileRead> (List String, List String)
walkFilesLenientSkipping skip root
```

`walkFilesLenient`, but a directory whose path satisfies `skip` is not
entered, as `walkFilesSkipping` skips one: the predicate sees the path
joined onto `root`, and `root` itself is never tested. A skipped
directory adds no files and no messages.

```medaka
> walkFilesLenientSkipping (_ => True) "stdlib/no-such-walk-doctest-dir"
([], ["ENOENT: stdlib/no-such-walk-doctest-dir: No such file or directory"])
```

### `WalkProblem`

```
data WalkProblem
  = WalkProblem { path : String, code : String, detail : String }
```

One thing a `walkTree` could not read: the path, the host's error token
and the host's message.

`path` is the path as the walk joined it onto the root. `code` is the token
`errCode` reads, or `""` when the host gave none. `detail` is the host's
text with neither the token nor the path.

Instances: `Eq`, `Debug`

### `walkTree`

```
walkTree : (String -> Bool) -> String -> <FileRead> (List (String, FileKind), List WalkProblem)
walkTree keep root
```

Every entry under `root` with its `FileKind`, and a `WalkProblem` for each
part of the tree that could not be read.

The entries come in the order `walkFilesLenient` lists files: sorted as
`walkFiles` sorts, a directory ahead of its contents, each path joined onto
`root`. `root` itself is not listed. A kind is judged as `entryKind` judges
it, without following a link. A directory is listed and then entered. A
symbolic link is listed and never followed, whatever it points at, so a
dangling link is a listed `SymbolicLink`, not a problem, and a link to its
own parent cannot trap the walk.

`keep` sees each entry's joined path before the entry is examined, and
`root` is never tested. An entry that `keep` refuses is not listed, not
examined and not entered, and it adds no problem.

A problem is an entry that could not be examined, a directory that could
not be read, or a `root` that cannot be read, which gives no entries and one
problem. An entry whose name is not UTF-8 is `EILSEQ`. The problems are in
walk order.

```medaka
> fst (walkTree (_ => True) "stdlib/no-such-walk-doctest-dir")
[]
> map (p => (p.path, p.code)) (snd (walkTree (_ => True) "stdlib/no-such-walk-doctest-dir"))
[("stdlib/no-such-walk-doctest-dir", "ENOENT")]
```

### `removeTree`

```
removeTree : String -> <FileRead, FileWrite> Result String Unit
removeTree path
```

Removes a file, a symbolic link, or a directory with everything under it.

A symbolic link is removed and never followed, so what it points at stays.
A directory the owner cannot read or search is given owner access first, so
a tree that holds one is still removed. `Ok ()` when the path does not
exist, as for `rm -rf`. An `Err` names the entry that failed, as
`walkFiles` does, and the entries not yet reached stay. An entry whose
name is not UTF-8 has no path a `String` can spell, so it stays, and the
`Err` (`EILSEQ`) names it as `listDir` reads it.

The path must be absolute and name something below `/`: `""`, `"/"`, a
relative path and a path with a `.` or `..` component are refused with an
`Err`, and nothing is touched.

```medaka
> removeTree ""
Err "EINVAL: removeTree: the path is empty"
> removeTree "/"
Err "EINVAL: removeTree: refusing the root directory"
> removeTree "tmp/x"
Err "EINVAL: removeTree: tmp/x is not an absolute path"
> removeTree "/tmp/../x"
Err "EINVAL: removeTree: /tmp/../x has a . or .. component"
> removeTree "/tmp/medaka-doctest-no-such-tree"
Ok ()
```

### `withTempDir`

```
withTempDir : String -> (String -> <e> a) -> <FileRead, FileWrite | e> Result String a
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
glob : String -> <FileRead> Result String (List String)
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
> glob "stdlib/no-such-glob-doctest-dir/*.mdk"
Err "ENOENT: stdlib/no-such-glob-doctest-dir: No such file or directory"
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

