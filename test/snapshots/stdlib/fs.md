# META
source_lines=1582
stages=DESUGAR,MARK
# SOURCE
{- | Files and directories: reading, writing, listing, walking and removing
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
   rejected there; see [ENGINES](ENGINES.md) for every engine. -}

import bytes.{Bytes, fromArrayAssumeByteDomain, toArray}
import core.{Result(..)}
import file_mode.{ownerOnlyMode}
import fs_host as Host
import io_error.{
  IoError, Kind(..), fromHostText, fromHostTextAt, new, newAt, toHostText
}
import list.{last, reverse, sort, sortOn}
import path.{basename, dirname, join, matchGlob, segments}
import string.{
  contains, drop, endsWith, indexOf, lastIndexOf, split, splitLines, startsWith,
  stripPrefix, stripSuffix, take
}

-- # Files and directories

{- | The contents of a file as a string, or `Err` when it cannot be read.

   A file that is not valid UTF-8 is an `Err`; read it with `readFileBytes`.

   > mapErr (e => e.kind) (readFile "stdlib/no-such-entry-doctest")
   Err NotFound
   > mapErr (e => e.subject) (readFile "stdlib/no-such-entry-doctest")
   Err (Some "stdlib/no-such-entry-doctest") -}
export
readFile : (path : String) -> <FileRead path> Result IoError String
readFile path = mapErr (fromHostTextAt path) (Host.readFileRaw path)

{- | The contents of a file as bytes, or `Err` when it cannot be read.

   > mapErr (e => e.kind) (readFileBytes "stdlib/no-such-entry-doctest")
   Err NotFound -}
export
readFileBytes : (path : String) -> <FileRead path> Result IoError Bytes
readFileBytes path =
  map
    fromArrayAssumeByteDomain
    (mapErr (fromHostTextAt path) (Host.readFileBytesRaw path))

{- | The lines of a file, or `Err` when the file cannot be read.

   Lines are split on `\n`, with a `\r` before it removed. A trailing
   newline does not produce a final empty line. `string.splitLines` reads
   text already in hand, such as `readAll ()`, the same way.

   > mapErr (e => e.kind) (readLines "stdlib/no-such-entry-doctest")
   Err NotFound -}
export
readLines : (path : String) -> <FileRead path> Result IoError (List String)
readLines path = map splitLines (readFile path)

-- | See [file modes and private writes](file_mode.md).
export import file_mode.{writeFilePrivate}

{- | Writes a string to a file, replacing any existing contents.

   The file is made when it does not exist; its directory is not. The write
   is not atomic: use `replaceDurably` where a reader must never see half of
   it. -}
export
writeFile : (path : String) -> String -> <FileWrite path> Result IoError Unit
writeFile path text = mapErr (fromHostTextAt path) (Host.writeFileRaw path text)

{- | Writes bytes to a file, replacing any existing contents.

   The file is made when it does not exist; its directory is not. -}
export
writeFileBytes : (path : String) ->
  Bytes ->
  <FileWrite path> Result IoError Unit
writeFileBytes path content =
  mapErr (fromHostTextAt path) (Host.writeFileBytesRaw path (toArray content))

{- | Appends a string to a file, making the file when it does not exist. -}
export
appendFile : (path : String) -> String -> <FileWrite path> Result IoError Unit
appendFile path text =
  mapErr (fromHostTextAt path) (Host.appendFileRaw path text)

{- | The names of the entries in a directory, in no particular order.

   The names are bare, without the directory in front. A name whose bytes are
   not valid UTF-8 reads with U+FFFD in their place, so it may not open the
   entry it came from. Sort the names, or walk with `walkFiles`, for a stable
   order.

   > mapErr (e => e.kind) (listDir "stdlib/fs.mdk")
   Err NotADirectory -}
export
listDir : (path : String) -> <FileRead path> Result IoError (List String)
listDir path = mapErr (fromHostTextAt path) (Host.listDirRaw path)

{- | Makes a directory.

   The parent must exist, and a path that exists already is an `Err` of kind
   `io_error.AlreadyExists`. `makeDirAll` makes the parents too and accepts a
   directory that is already there. -}
export
makeDir : (path : String) -> <FileWrite path> Result IoError Unit
makeDir path = mapErr (fromHostTextAt path) (Host.makeDirRaw path)

{- | Deletes a file.

   A directory is an `Err`: `removeDir` deletes an empty one and `removeTree`
   a whole tree. -}
export
removeFile : (path : String) -> <FileWrite path> Result IoError Unit
removeFile path = mapErr (fromHostTextAt path) (Host.removeFileRaw path)

{- | Deletes an empty directory.

   A directory that still has entries is an `Err` of kind
   `io_error.DirectoryNotEmpty`; `removeTree` deletes one with its contents. -}
export
removeDir : (path : String) -> <FileWrite path> Result IoError Unit
removeDir path = mapErr (fromHostTextAt path) (Host.removeDirRaw path)

{- | Moves or renames a path, replacing a file that is already at the
   destination.

   A source that is a symbolic link is refused, with an `Err` of kind
   `io_error.NotCapable`: moving a link changes what a name resolves to, and
   `renameLink` does that. A failure is about the source path, and a
   destination that the granted authority refuses is about the destination. -}
export
rename : (src : String) ->
  (dst : String) ->
  <FileWrite src, FileWrite dst> Result IoError Unit
rename src dst = mapErr (moveError src dst) (Host.renameRaw src dst)

{- | Moves or renames a symbolic link, replacing a file that is already at
   the destination.

   The text the link holds is not read or changed, so a relative target is
   read against the link's new directory. A source that is not a link is an
   `Err` of kind `io_error.InvalidInput`. A failure is about the source
   path, and a destination that the granted authority refuses is about the
   destination. -}
export
renameLink : (src : String) ->
  (dst : String) ->
  <FileWrite src, FileWrite dst, FileLink> Result IoError Unit
renameLink src dst = mapErr (moveError src dst) (Host.renameLinkRaw src dst)

-- A failed move of `src` to `dst` is about `src`, and a refusal of `dst` about `dst`.
moveError : String -> String -> String -> IoError
moveError src dst e =
  if refuses dst (fromHostText e).message then
    fromHostTextAt dst e
  else
    fromHostTextAt src e

-- Whether the host's message is the refusal of `path` by the granted authority,
-- in one of the wordings an engine gives it.
refuses : String -> String -> Bool
refuses path message =
  any
    (said => startsWith "\{path} \{said}" message)
    [
      "is outside the granted authority",
      "cannot be resolved to a real path",
      "resolves through a name that is not UTF-8",
    ]

{- | The absolute path with `.`, `..` and symbolic links resolved.

   The path must exist: a missing one is an `Err` of kind `io_error.NotFound`.

   > mapErr (e => e.kind) (canonicalizePath "stdlib/no-such-entry-doctest")
   Err NotFound -}
export
canonicalizePath : (path : String) -> <FileRead path> Result IoError String
canonicalizePath path =
  mapErr (fromHostTextAt path) (Host.canonicalizePathRaw path)

{- | The text a symbolic link holds, as it was stored.

   A relative target stays relative and is not resolved. A path that is not a
   link is an `Err` of kind `io_error.InvalidInput`.

   > mapErr (e => e.kind) (readLink "stdlib/fs.mdk")
   Err InvalidInput -}
export
readLink : (path : String) -> <FileRead path> Result IoError String
readLink path = mapErr (fromHostTextAt path) (Host.readLinkRaw path)

{- | Makes `path` a symbolic link that holds `target`.

   The target is stored as written and need not exist. Nothing is replaced: a
   `path` that exists, of any kind, is an `Err` of kind
   `io_error.AlreadyExists`. -}
export
createSymlink : (target : String) ->
  (path : String) ->
  <FileWrite path, FileLink> Result IoError Unit
createSymlink target path =
  mapErr (fromHostTextAt path) (Host.createSymlinkRaw target path)

{- | A path's permission bits, `0` to `4095`.

   `0o600` is `rw-------`. A symbolic link is followed. -}
export
fileMode : (path : String) -> <FileRead path> Result IoError Int
fileMode path = mapErr (fromHostTextAt path) (Host.fileModeRaw path)

{- | Sets a path's permission bits.

   The mode must lie in `0` to `4095`: `0o755` is `rwxr-xr-x`. A symbolic
   link is not followed. -}
export
setFileMode : (path : String) -> Int -> <FileWrite path> Result IoError Unit
setFileMode path mode =
  mapErr (fromHostTextAt path) (Host.setFileModeRaw path mode)

{- | Sets a file's modification time, in seconds since the Unix epoch.

   The access time is set to the same instant, and a symbolic link is
   followed. A time that is negative or not finite is an `Err`. -}
export
setModifiedTime : (path : String) ->
  Float ->
  <FileWrite path> Result IoError Unit
setModifiedTime path seconds =
  mapErr (fromHostTextAt path) (Host.setModifiedTimeRaw path seconds)

{- | Flushes a file's or a directory's contents to durable storage.

   A `rename` is durable once its containing directory is flushed. -}
export
fsync : (path : String) -> <FileWrite path> Result IoError Unit
fsync path = mapErr (fromHostTextAt path) (Host.fsyncRaw path)

-- # Metadata

{- | What `stat` reports about a path: its size in bytes, whether it is a
   directory, whether it is a regular file, and its modification time in
   seconds since the Unix epoch, with the fraction the file system keeps, so
   two writes in the same second can tell apart. -}
public export data FileStat = FileStat {
  size : Int,
  isDir : Bool,
  isFile : Bool,
  mtime : Float,
} deriving (Eq, Debug)

{- | The metadata of a path as a `FileStat`, or `Err` when the path cannot
   be examined, for instance because it does not exist. -}
export
stat : (path : String) -> <FileRead path> Result IoError FileStat
stat p =
  map
    ((sz, d, f, m) => FileStat { size = sz, isDir = d, isFile = f, mtime = m })
    (mapErr (fromHostTextAt p) (statFile p))

{- | Whether a path is a directory, or `Err` when the path cannot be
   examined, for instance because it does not exist: `fileExists` asks
   that. -}
export
isDir : (path : String) -> <FileRead path> Result IoError Bool
isDir p = map (st => st.isDir) (stat p)

{- | Whether a path is a regular file, or `Err` when the path cannot be
   examined, for instance because it does not exist: `fileExists` asks
   that. -}
export
isFile : (path : String) -> <FileRead path> Result IoError Bool
isFile p = map (st => st.isFile) (stat p)

{- | The size of a file in bytes. -}
export
fileSize : (path : String) -> <FileRead path> Result IoError Int
fileSize p = map (st => st.size) (stat p)

{- | What an entry is: a regular file, a directory, a symbolic link, or
   anything else (a named pipe, a socket, a device). -}
public export data FileKind =
  | RegularFile
  | Directory
  | SymbolicLink
  | SpecialFile
  deriving (Eq, Debug)

{- | The kind of the entry at a path, judged without following a symbolic
   link: a link is a `SymbolicLink` whatever it points at, a dangling one and
   a link to a directory included.

   A path that cannot be examined is an `Err`, for a missing one of kind
   `io_error.NotFound`. Use it to branch on all four kinds with one call; when
   only links matter, `isSymlink` alone is enough.

   > entryKind "stdlib"
   Ok Directory
   > entryKind "stdlib/fs.mdk"
   Ok RegularFile
   > mapErr (e => e.kind) (entryKind "stdlib/no-such-entry-doctest")
   Err NotFound -}
export
entryKind : (path : String) -> <FileRead path> Result IoError FileKind
entryKind path = do
  link <- mapErr (fromHostTextAt path) (isSymlink path)
  if link then Ok SymbolicLink else map kindOfStat (stat path)

kindOfStat : FileStat -> FileKind
kindOfStat st
  | st.isDir = Directory
  | st.isFile = RegularFile
  | otherwise = SpecialFile

-- # Programs

{- | The path of a program, found as a shell finds it, or `None` when there is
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
   "/bin/sh"`. -}
export
findProgram : String -> <Env, FileRead> Option String
findProgram name =
  if name == "" then
    None
  else if startsWith "/" name then
    if isProgramFile name then Some name else None
  else if contains "/" name then
    programIn "." name
  else do
    searchPath <- getEnv "PATH"
    firstProgram name (split ":" searchPath)

-- A file that is a regular file and has an execute bit set for someone.
isProgramFile : (path : String) -> <FileRead path> Bool
isProgramFile path = match statFile path
  Ok (_, _, True, _) => match Host.fileModeRaw path
    Ok mode => bitAnd mode 73 /= 0
    Err _ => False
  _ => False

firstProgram : String -> List String -> <Env, FileRead> Option String
firstProgram _ [] = None
firstProgram name (dir :: rest) = match programIn dir name
  Some found => Some found
  None => firstProgram name rest

-- The program `name` in a `PATH` entry, as an absolute path.
programIn : String -> String -> <Env, FileRead> Option String
programIn dir name = do
  base <- absoluteDir dir
  let candidate = join base name
  if isProgramFile candidate then Some candidate else None

-- A `PATH` entry made absolute: empty and `.` mean the current directory, which
-- is also where a relative entry starts. None when that cannot be read.
absoluteDir : String -> <Env> Option String
absoluteDir dir =
  if startsWith "/" dir then
    Some dir
  else match currentDir ()
    Err _ => None
    Ok here => Some (if dir == "" || dir == "." then here else join here dir)

-- # Operations

{- | Creates an empty file at `path` only if nothing is there yet: `Ok True`
   when this call created it, `Ok False` when the path already existed, file
   or not. Of several programs creating the same path at once, exactly one
   gets `Ok True`, so the file can serve as a lock or as the claim on a job.
   The new file is readable and writable by its owner only (`0600`).

   `Err` is a failure other than an existing path, such as a missing parent
   directory. -}
export
createNew : (path : String) -> <FileWrite path> Result IoError Bool
createNew path = mapErr (fromHostTextAt path) (createPrivateEntryRaw path False)

{- | Copies the bytes of `src` to `dst`, replacing any existing `dst`.

   A `dst` that did not exist gets the permission bits of `src`, so a script
   that is executable stays executable. An existing `dst` keeps the mode it
   had. Nothing else is kept: the owner, the group and the times of the copy
   are those of a new file. On Wasm a new `dst` takes the default mode.

   A read failure leaves the destination untouched, even when the paths
   refer to the same file. Native programs, the evaluator, and the VM copy
   in fixed-size chunks and need temporary disk space for the source bytes.
   Wasm reads the whole source into memory before writing. -}
export
copyFile : (src : String) ->
  (dst : String) ->
  <FileRead src, FileWrite dst> Result IoError Unit
copyFile src dst = mapErr (copyError src dst) (copyFileRaw src dst)

-- The host's text names the path that failed, the source or the destination.
copyError : String -> String -> String -> IoError
copyError src dst e =
  let read = fromHostText e
  if startsWith "\{src}: " read.message || refuses src read.message then
    fromHostTextAt src e
  else if startsWith "\{dst}: " read.message || refuses dst read.message then
    fromHostTextAt dst e
  else
    read

{- | Rewrites the file at `path` with the result of `f` applied to its text.

   `Err` from `f` writes nothing and is returned as an `io_error.InvalidData`
   error about `path` whose message is `f`'s text. The file is written only
   when the new text differs from what was read, so an unchanged edit leaves
   the modification time alone. The write is a plain `writeFile`, not a durable
   replace.

   `f` may perform effects of its own. It runs once, after the file is read. -}
export
editFile : (path : String) ->
  (String -> <e> Result String String) ->
  <FileRead path, FileWrite path | e> Result IoError Unit
editFile path f = do
  text <- readFile path
  edited <- mapErr (newAt path InvalidData) (f text)
  if edited == text then Ok () else writeFile path edited

{- | Rewrites each file with the result of its function applied to its text,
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
   paths only refuses a program that calls it. -}
export
editFiles : List (String, String -> <e> Result String String) ->
  <FileRead, FileWrite | e> Result IoError Unit
editFiles edits = do
  planned <- planEdits edits []
  writeChanged planned

-- A file being edited: the file itself, the path it was first given by, the
-- text read and the text to write.
data Planned = Planned {
  file : String,
  path : String,
  before : String,
  after : String,
}

-- The files of `edits` after their functions, newest first in `done`.
planEdits : List (String, String -> <e> Result String String) ->
  List Planned ->
  <FileRead | e> Result IoError (List Planned)
planEdits [] done = Ok (reverse done)
planEdits ((path, f) :: rest) done = do
  file <- canonicalizePath path
  entry <- plannedFor file path done
  after <- mapErr (newAt path InvalidData) (f entry.after)
  planEdits rest (replacePlanned { entry | after = after } done)

plannedFor : String ->
  String ->
  List Planned ->
  <FileRead> Result IoError Planned
plannedFor file path done = match find (p => p.file == file) done
  Some entry => Ok entry
  None =>
    map
      (text =>
        Planned { file = file, path = path, before = text, after = text })
      (readFile path)

-- `done` with `entry` in the place of the one for its file, or in front.
replacePlanned : Planned -> List Planned -> List Planned
replacePlanned entry done =
  if any (p => p.file == entry.file) done then
    map (p => if p.file == entry.file then entry else p) done
  else
    entry :: done

writeChanged : List Planned -> <FileWrite> Result IoError Unit
writeChanged [] = Ok ()
writeChanged (entry :: rest) = do
  () <- if entry.after == entry.before then
    Ok ()
  else
    writeFile entry.path entry.after
  writeChanged rest

{- | Copies the directory `src` to a new directory `dst`, every regular file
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

   > mapErr (e => e.kind) (copyTree "stdlib/no-such-copytree-doctest-dir" "/no-such-copytree-doctest-dst")
   Err NotFound -}
export
copyTree : String -> String -> <FileRead, FileWrite> Result IoError Unit
copyTree src dst =
  if src == "" || dst == "" then
    Err (new NotFound "copyTree: empty path")
  else if fileExists dst || listedInParent dst then
    Err (newAt dst AlreadyExists "already exists")
  else do
    st <- stat src
    if not st.isDir then
      Err (newAt src NotADirectory "not a directory")
    else do
      dirs <- walkFilesTo FilesAndDirs (-1) (_ => False) src
      files <- walkFiles src
      () <- makeDirAll dst
      copyEntries "\{optionOr src (stripSuffix "/" src)}/" dst (dirs ++ files)

-- Whether `path` is named in its parent directory. `fileExists` follows
-- links, so it misses a dangling one.
listedInParent : String -> <FileRead> Bool
listedInParent path =
  let bare = withoutTrailingSlashes path
  match Host.listDirRaw (dirname bare)
    Ok names => elem (basename bare) names
    Err _ => False

withoutTrailingSlashes : String -> String
withoutTrailingSlashes path = match stripSuffix "/" path
  Some shorter => withoutTrailingSlashes shorter
  None => path

-- Copies the entries under the source into `dst`, where `prefix` is the
-- `src/` every entry starts with, and an entry that ends in `/` is a
-- directory. The directories come first, so each exists by the time its
-- files are copied. An explicit `match` chain keeps each pass as deep as one
-- entry, as in `walkSorted`.
copyEntries : String ->
  String ->
  List String ->
  <FileRead, FileWrite> Result IoError Unit
copyEntries prefix dst entries0 = go entries0
  where
    go [] = Ok ()
    go (entry :: rest) =
      let rel = optionOr entry (stripPrefix prefix entry)
      -- Bound: a `do` bind on the copy result adds one frame for every entry of the tree.
      -- lint-disable-next-line rule-passthrough-arm
      match copyEntry entry (join dst rel)
        Err e => Err e
        Ok _ => go rest

-- One entry: a directory (listed with a trailing `/`) is created, a file is
-- copied.
copyEntry : String -> String -> <FileRead, FileWrite> Result IoError Unit
copyEntry from to =
  if endsWith "/" from then
    let dir = optionOr to (stripSuffix "/" to)
    makeDir dir
  else
    copyFile from to

{- | The error token that opens a `runtime` extern's `Err` text, or `""`
   when none does.

   A token is the text before the first `": "` when it is an `E` followed by
   one or more of `A-Z`, `0-9` and `_`. The functions of this module return an
   `IoError`, whose code and kind say the same without this.

   > errCode "ENOENT: No such file or directory"
   "ENOENT"
   > errCode "No such file or directory"
   "" -}
export
errCode : String -> String
errCode e =
  let read = fromHostText e
  if read.message == e then "" else read.code

-- The error for `e`, the host's text about the entry `full` that a walk
-- listed. `listDir` spells a name that is not UTF-8 with U+FFFD for its bad
-- bytes, and the path that spells names nothing, so its `io_error.NotFound` would
-- blame a file that is there.
entryError : String -> String -> IoError
entryError full e = unspeakable full (fromHostTextAt full e)

unspeakable : String -> IoError -> IoError
unspeakable full e =
  if contains "\u{fffd}" full && e.kind == NotFound then
    newAt
      full
      InvalidData
      "the name of this entry is not UTF-8, so no path names it"
  else
    e

{- | Replaces `target` with `content` so that a crash leaves either the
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

   > mapErr (e => e.kind) (replaceDurably "stdlib/no-such-doctest-dir/r.tmp" "stdlib/no-such-doctest-dir/r" "v1")
   Err NotFound -}
export
replaceDurably : String ->
  String ->
  String ->
  <FileRead, FileWrite> Result IoError Unit
replaceDurably staged target content = do
  () <- mapErr
    (fromHostTextAt staged)
    (writeFileMode staged (keptMode target) content)
  commitStaged staged target

{- | Replaces `target` with the bytes `content`, as `replaceDurably` replaces
   it with a string: a crash leaves either the old file or the new one, the
   new file has the permission bits `target` already has or `0600` when it is
   new, `staged` must be on the same filesystem as `target`, and a `target`
   that is a symbolic link is replaced, not written through.

   > mapErr (e => e.kind) (replaceDurablyBytes "stdlib/no-such-doctest-dir/r.tmp" "stdlib/no-such-doctest-dir/r" (Bytes.encodeUtf8 "v1"))
   Err NotFound -}
export
replaceDurablyBytes : String ->
  String ->
  Bytes ->
  <FileRead, FileWrite> Result IoError Unit
replaceDurablyBytes staged target content = do
  -- The empty write leaves `staged` at its mode before any byte of `content`
  -- is written, and the byte write truncates it without changing that mode.
  () <- mapErr
    (fromHostTextAt staged)
    (writeFileMode staged (keptMode target) "")
  () <- mapErr
    (fromHostTextAt staged)
    (Host.writeFileBytesRaw staged (toArray content))
  commitStaged staged target

-- Flushes `staged`, renames it onto `target` and flushes `target`'s
-- directory. A failed rename names both paths, as `staged -> target`.
commitStaged : String -> String -> <FileRead, FileWrite> Result IoError Unit
commitStaged staged target = do
  () <- fsync staged
  () <- mapErr (renameError staged target) (Host.renameRaw staged target)
  let dir = dirname target
  fsync dir

-- A failed `rename` of `staged` onto `target`: the host names `staged`, and
-- the error is about both, as `staged -> target`.
renameError : String -> String -> String -> IoError
renameError staged target e = about "\{staged} -> \{target}" e

-- The error `e` describes, about `subject`, whatever path the host named: the
-- message is the text after the last `": "`, which the host's own message
-- never holds.
about : String -> String -> IoError
about subject e =
  let read = fromHostText e
  { read | subject = Some subject, message = textAfterLastColon read.message }

textAfterLastColon : String -> String
textAfterLastColon rest = match lastIndexOf ": " rest
  Some i => drop (i + 2) rest
  None => rest

-- The permission bits of `target`, or the owner-only mode for a new file.
keptMode : String -> <FileRead> Int
keptMode target = match Host.fileModeRaw target
  Ok mode => bitAnd mode 511
  Err _ => ownerOnlyMode

{- | Creates a directory and every missing parent, like `mkdir -p`.

   A directory that already exists, or a link to one, is not an error. A path
   that holds anything else (a regular file, a dangling link, a link to a file)
   is an `io_error.AlreadyExists` error, as `mkdir -p` reports it. A path below
   a regular file is a `io_error.NotADirectory` error. A path below a dangling
   link is a `io_error.NotFound` error, not the link's
   `io_error.AlreadyExists`. The error's subject is `path`. -}
export
makeDirAll : String -> <FileRead, FileWrite> Result IoError Unit
makeDirAll path = mapErr (about path) (makeDirs path)

-- `makeDirAll` before its `Err` is named for `path`: the host's own text, where a
-- failure while making a parent names that parent, which the walk reads codes
-- from.
makeDirs : String -> <FileRead, FileWrite> Result String Unit
makeDirs path =
  if path == "" || path == "." || path == "/" then
    Ok ()
  else match Host.makeDirRaw path
    Ok _ => Ok ()
    Err e => match errCode e
      "EEXIST" => existingDir path e
      "ENOENT" => match makeDirs (dirname path)
        Ok _ => match Host.makeDirRaw path
          Ok _ => Ok ()
          Err e2 =>
            if errCode e2 == "EEXIST" then existingDir path e2 else Err e2
        Err pe => if errCode pe == "EEXIST" then Err e else Err pe
      _ => Err e

-- `e` is the `EEXIST` error `makeDir` returned for `path`: it stands unless `path` is a directory, links followed.
existingDir : String -> String -> <FileRead> Result String Unit
existingDir path e = match isDir path
  Ok True => Ok ()
  _ => Err e

-- The examples use absolute paths: a relative one resolves against the directory the doctests run from, and would create directories there.
{- | Creates a directory and every missing parent, like `makeDirAll`, and
   makes each directory it creates durable by flushing that directory's
   parent right after creating it.

   An existing directory is left alone and nothing is flushed. Anything else
   at the path is answered as `makeDirAll` answers it.

   Known limit: a directory that already exists is taken to be durable.
   That is false for a directory whose creator stopped between creating it
   and flushing its parent. A later call finds it present and skips the
   flush, so a crash after that can still lose it.

   > mapErr (e => e.kind) (makeDirAllDurably "/dev/null")
   Err AlreadyExists
   > mapErr (e => e.kind) (makeDirAllDurably "/dev/null/sub")
   Err NotADirectory -}
export
makeDirAllDurably : String -> <FileRead, FileWrite> Result IoError Unit
makeDirAllDurably path = match durableWalk path
  Ok () => Ok ()
  Err (Unmade e) => Err e
  Err (Unflushed e) => Err e

-- Both constructors are failures: which step failed decides whether the walk goes on.
-- lint-disable-next-line rule-clone-type
data DurableErr = Unmade IoError | Unflushed IoError

-- A failed flush below means nothing further is created; a failed creation below means `path`'s own `makeDirAll` answer is the verdict.
durableWalk : String -> <FileRead, FileWrite> Result DurableErr Unit
durableWalk path =
  if path == "" || path == "." || path == "/" || isDir path == Ok True then
    Ok ()
  else match durableWalk (dirname path)
    Ok () => match makeDirAll path
      Err e => Err (Unmade e)
      Ok () => match Host.fsyncRaw (dirname path)
        Err e => Err (Unflushed (fromHostTextAt (dirname path) e))
        Ok () => Ok ()
    Err (Unflushed e) => Err (Unflushed e)
    Err (Unmade pe) => match makeDirAll path
      Err e => Err (Unmade e)
      Ok () => Err (Unmade pe)

{- | Every path under a directory, files and subdirectories both, depth
   first.

   Each result is the full path, joined onto `root`. `Err` on the first
   directory that cannot be read or entry that cannot be examined. The
   error's subject is the path that failed. -}
export
walkDir : String -> <FileRead> Result IoError (List String)
walkDir root = do
  entries <- listDir root
  walkEntries root entries

-- Each directory's result is built forward, so no pass is as deep as the
-- tree's total entry count: `run` has no tail calls, and a depth-limited
-- evaluator would otherwise overflow on a large tree.  The explicit `match`
-- chain, not a `do` block, keeps the per-entry frame count of a flat directory
-- at its current limit.
walkEntries : String -> List String -> <FileRead> Result IoError (List String)
walkEntries _ [] = Ok []
-- lint-disable-next-line rule-bind-chain-to-do
walkEntries root (name :: rest) =
  let full = join root name
  -- Bound: a `do` chain costs more frames per entry on the widest directory `run` can walk.
  -- lint-disable-next-line rule-passthrough-arm
  match stat full
    Err e => Err e
    Ok st =>
      -- Bound: a `do` bind on the `stat` result adds one frame for every entry of the directory.
      if st.isDir then match Host.listDirRaw full
        Err e => Err (fromHostTextAt full e)
        -- Bound: a `do` bind on the `listDir` result adds one frame for every nested directory.
        -- lint-disable-next-line rule-passthrough-arm
        Ok subs => match walkEntries full subs
          Err e => Err e
          Ok inner =>
            map (after => full :: inner ++ after) (walkEntries root rest)
      else
        map (full :: _) (walkEntries root rest)

{- | Every regular file under `root`, in plain string order.

   Each result is the full path, joined onto `root`; directories are not
   listed, and `Ok []` means there are no files. `Err` on the first
   directory that cannot be read or entry that cannot be examined. The order
   does not depend on the host's `listDir` order, so the result is stable.
   Symbolic links are followed through `stat`, as `walkDir` does, so a link
   to a directory is walked and a link loop reports an `Err`. An error's
   subject is the path that failed.

   A working tree can hold two kinds of entry that cannot be examined. A
   dangling link is one, which an editor leaves as a lock file. An entry whose
   name is not UTF-8 is the other: no `String` path names it, and its error is
   `io_error.InvalidData`, about the name as `listDir` spells it. A tree that
   may hold either needs `walkFilesLenient`, which goes on past an entry it
   cannot read and does not enter a link to a directory;
   `walkFilesLenientSkipping` also skips directories.

   > mapErr (e => e.kind) (walkFiles "stdlib/no-such-walk-doctest-dir")
   Err NotFound -}
export
walkFiles : String -> <FileRead> Result IoError (List String)
walkFiles root = walkFilesSkipping (_ => False) root

{- | `walkFiles`, but a directory whose path satisfies `skip` is not entered.

   The path the predicate sees is the one `walkFiles` would report for that
   directory, joined onto `root`. `root` itself is never tested, so a
   predicate that holds for it still walks it.
   An `Err` has the shape `walkFiles` gives it.

   `skip` may perform effects of its own. It is asked once for each directory
   the walk reaches, in the order the host lists a directory's entries, which
   is not the sorted order of the result.

   > mapErr (e => e.kind) (walkFilesSkipping (_ => True) "stdlib/no-such-walk-doctest-dir")
   Err NotFound -}
export
walkFilesSkipping : (String -> <e> Bool) ->
  String ->
  <FileRead | e> Result IoError (List String)
walkFilesSkipping skip root = walkFilesTo FilesOnly (-1) skip root

-- What a walk reports: only the files, or the directories as well.
data WalkKind = FilesOnly | FilesAndDirs

listsDirs : WalkKind -> Bool
listsDirs FilesOnly = False
listsDirs FilesAndDirs = True

-- The walk of `walkFilesSkipping`, descending at most `levels` directories
-- below `root` when `levels` is positive and without limit when it is
-- negative. Files in `root` are one level down, so a bound of 1 stats only
-- `root`'s own entries. With `FilesAndDirs`, the result lists directories (each as
-- its path plus a `/`, ahead of its contents) instead of files, and a
-- directory at the last level is listed without being entered.
walkFilesTo : WalkKind ->
  Int ->
  (String -> <e> Bool) ->
  String ->
  <FileRead | e> Result IoError (List String)
walkFilesTo kind levels skip root = match Host.listDirRaw root
  Err e => Err (fromHostTextAt root e)
  Ok names => walkDirSorted kind levels skip root names

-- A directory's entries, kept when a file or a directory not skipped, each as
-- (sort key, full path, is a directory). A directory's key ends in `/`, so
-- ordering the entries by key orders every path beneath them as plain
-- strings: no name contains `/`.
type WalkEntry = (String, String, Bool)

-- Sorting each directory's entries, rather than the whole result, keeps every
-- pass as deep as one directory is wide: `run` has no tail calls, and a sort
-- of the full result would overflow on a large tree.  Each directory's result
-- is built forward by explicit `match` chains, as in `walkEntries`.
collectEntries : WalkKind ->
  Int ->
  (String -> <e> Bool) ->
  String ->
  List String ->
  <FileRead | e> Result IoError (List WalkEntry)
collectEntries kind levels skip root names0 = go names0
  where
    go [] = Ok []
    -- A `do` chain would cost more frames per entry than the explicit `match` chain, as walkDirSorted notes.
    -- lint-disable-next-line rule-bind-chain-to-do
    go (name :: rest) =
      let full = join root name
      match stat full
        Err e => Err (unspeakable full e)
        Ok st =>
          if st.isDir then
            if skip full || levels == 1 && not (listsDirs kind) then
              go rest
            else
              map (("\{name}/", full, True) :: _) (go rest)
          else if st.isFile then
            map ((name, full, False) :: _) (go rest)
          else
            go rest

-- A `do` chain would cost more frames per entry than the explicit `match`
-- chains here, lowering the widest directory `run` can walk; the pass-through
-- `Err` arms stay for that reason.
walkDirSorted : WalkKind ->
  Int ->
  (String -> <e> Bool) ->
  String ->
  List String ->
  <FileRead | e> Result IoError (List String)
-- lint-disable-next-line rule-bind-chain-to-do
walkDirSorted kind levels skip root names =
  let collected = collectEntries kind levels skip root names
  -- Bound: a `do` bind on `collected` adds one frame per directory level of the walk.
  -- lint-disable-next-line rule-passthrough-arm
  match collected
    Err e => Err e
    Ok entries =>
      walkSorted kind levels skip (sortOn ((key, _, _) => key) entries)

walkSorted : WalkKind ->
  Int ->
  (String -> <e> Bool) ->
  List WalkEntry ->
  <FileRead | e> Result IoError (List String)
walkSorted kind levels skip xs0 = go xs0
  where
    go [] = Ok []
    -- A `do` chain per entry would cost more frames per entry than this `match`
    -- chain, lowering the widest directory `run` can walk.
    -- lint-disable-next-line rule-bind-chain-to-do
    go ((_, full, isDirectory) :: rest) =
      if isDirectory then
        if listsDirs kind && levels == 1 then
          map ("\{full}/" :: _) (go rest)
        else match Host.listDirRaw full
          Err e => Err (fromHostTextAt full e)
          -- Bound: a `do` bind on the recursive `walkDirSorted` result adds one frame per directory level.
          -- lint-disable-next-line rule-passthrough-arm
          Ok subs => match walkDirSorted kind (belowLevel levels) skip full subs
            Err e => Err e
            Ok inner =>
              let here = if listsDirs kind then "\{full}/" :: inner else inner
              map (here ++ _) (go rest)
      else if listsDirs kind then
        go rest
      else
        map (full :: _) (go rest)

belowLevel : Int -> Int
belowLevel levels = if levels < 0 then levels else levels - 1

{- | `walkFiles` for a tree that may hold entries it cannot read: the regular
   files under `root`, and an error for each entry that could not be read.

   The files are listed as `walkFiles` lists them, each joined onto `root` and
   in the same order. Each error is the one `walkFiles` would have stopped
   with, its subject the path that failed, and the errors are in walk order. A
   directory that cannot be read, an entry that cannot be examined and a
   symbolic link whose target cannot be examined (a dangling link) are each
   reported, and the walk goes on; so is an entry whose name is not UTF-8,
   as `io_error.InvalidData`. A symbolic link to a file is listed as a
   file. A symbolic link to a directory is neither listed nor entered, so a
   link that points at its own parent cannot trap the walk. A `root` that
   cannot be read gives no files and one error.

   > map (e => e.kind) (snd (walkFilesLenient "stdlib/no-such-walk-doctest-dir"))
   [NotFound] -}
export
walkFilesLenient : String -> <FileRead> (List String, List IoError)
walkFilesLenient root = walkFilesLenientSkipping (_ => False) root

{- | `walkFilesLenient`, but a directory whose path satisfies `skip` is not
   entered, as `walkFilesSkipping` skips one: the predicate sees the path
   joined onto `root`, and `root` itself is never tested. A skipped
   directory adds no files and no errors.

   > map (e => e.kind) (snd (walkFilesLenientSkipping (_ => True) "stdlib/no-such-walk-doctest-dir"))
   [NotFound] -}
export
walkFilesLenientSkipping : (String -> <e> Bool) ->
  String ->
  <FileRead | e> (List String, List IoError)
walkFilesLenientSkipping skip root = match Host.listDirRaw root
  Err e => ([], [fromHostTextAt root e])
  Ok names => lenientDir skip root names

-- What `walkFilesLenient` does with an entry: list it, enter it, report an
-- error about it, or leave it out (a link to a directory, a socket).
data LenientKind = LenientFile | LenientDir | LenientBad IoError | LenientSkip

-- An entry as (sort key, full path, kind). The key is the one `walkFilesTo`
-- sorts by, so the two walks list files in the same order.
type LenientEntry = (String, String, LenientKind)

lenientKind : String -> <FileRead> LenientKind
lenientKind full = match isSymlink full
  Err e => LenientBad (entryError full e)
  Ok linked => match stat full
    Err e => LenientBad (unspeakable full e)
    Ok st =>
      if st.isFile then
        LenientFile
      else if st.isDir && not linked then
        LenientDir
      else
        LenientSkip

lenientCollect : (String -> <e> Bool) ->
  String ->
  List String ->
  <FileRead | e> List LenientEntry
lenientCollect skip root names = go names
  where
    go [] = []
    go (name :: rest) =
      let full = join root name
      match lenientKind full
        LenientSkip => go rest
        LenientDir =>
          if skip full then
            go rest
          else
            ("\{name}/", full, LenientDir) :: go rest
        kind => (name, full, kind) :: go rest

lenientDir : (String -> <e> Bool) ->
  String ->
  List String ->
  <FileRead | e> (List String, List IoError)
lenientDir skip root names =
  lenientSorted
    skip
    (sortOn ((key, _, _) => key) (lenientCollect skip root names))

lenientSorted : (String -> <e> Bool) ->
  List LenientEntry ->
  <FileRead | e> (List String, List IoError)
lenientSorted _ [] = ([], [])
lenientSorted skip ((_, full, kind) :: rest) =
  let (files, notes) = lenientSorted skip rest
  match kind
    LenientFile => (full :: files, notes)
    LenientBad note => (files, note :: notes)
    LenientSkip => (files, notes)
    LenientDir => match Host.listDirRaw full
      Err e => (files, fromHostTextAt full e :: notes)
      Ok subs =>
        let (innerFiles, innerNotes) = lenientDir skip full subs
        (innerFiles ++ files, innerNotes ++ notes)

{- | Every entry under `root` with its `FileKind`, and an error for each part
   of the tree that could not be read.

   The entries come in the order `walkFilesLenient` lists files: sorted as
   `walkFiles` sorts, a directory ahead of its contents, each path joined onto
   `root`. `root` itself is not listed. A kind is judged as `entryKind` judges
   it, without following a link. A directory is listed and then entered. A
   symbolic link is listed and never followed, whatever it points at, so a
   dangling link is a listed `SymbolicLink`, not a problem, and a link to its
   own parent cannot trap the walk.

   `keep` sees each entry's joined path before the entry is examined, and
   `root` is never tested. An entry that `keep` refuses is not listed, not
   examined and not entered, and it adds no problem. `keep` may perform
   effects of its own, and is asked once for each entry, in the order the host
   lists a directory's entries.

   An error is an entry that could not be examined, a directory that could not
   be read, or a `root` that cannot be read, which gives no entries and one
   error. Its subject is the path as the walk joined it onto the root. An entry
   whose name is not UTF-8 is `io_error.InvalidData`. The errors are in walk
   order.

   > fst (walkTree (_ => True) "stdlib/no-such-walk-doctest-dir")
   []
   > map (e => (e.subject, e.kind)) (snd (walkTree (_ => True) "stdlib/no-such-walk-doctest-dir"))
   [(Some "stdlib/no-such-walk-doctest-dir", NotFound)] -}
export
walkTree : (String -> <e> Bool) ->
  String ->
  <FileRead | e> (List (String, FileKind), List IoError)
walkTree keep root = match Host.listDirRaw root
  Err e => ([], [entryError root e])
  Ok names => treeDir keep root names

-- An entry as (sort key, full path, its kind or the problem with it), keyed as
-- `walkFilesTo` keys.
type TreeEntry = (String, String, Result IoError FileKind)

treeCollect : (String -> <e> Bool) ->
  String ->
  List String ->
  <FileRead | e> List TreeEntry
treeCollect keep root names = go names
  where
    go [] = []
    go (name :: rest) =
      let full = join root name
      if not (keep full) then
        go rest
      else match entryKind full
        Err e => (name, full, Err (unspeakable full e)) :: go rest
        Ok Directory => ("\{name}/", full, Ok Directory) :: go rest
        Ok kind => (name, full, Ok kind) :: go rest

treeDir : (String -> <e> Bool) ->
  String ->
  List String ->
  <FileRead | e> (List (String, FileKind), List IoError)
treeDir keep root names =
  treeSorted keep (sortOn ((key, _, _) => key) (treeCollect keep root names))

treeSorted : (String -> <e> Bool) ->
  List TreeEntry ->
  <FileRead | e> (List (String, FileKind), List IoError)
treeSorted _ [] = ([], [])
treeSorted keep ((_, full, item) :: rest) =
  let (entries, problems) = treeSorted keep rest
  match item
    Err problem => (entries, problem :: problems)
    Ok Directory => match Host.listDirRaw full
      Err e => ((full, Directory) :: entries, entryError full e :: problems)
      Ok subs =>
        let (innerEntries, innerProblems) = treeDir keep full subs
        (
          (full, Directory) :: innerEntries ++ entries,
          innerProblems ++ problems,
        )
    Ok kind => ((full, kind) :: entries, problems)

{- | Removes a file, a symbolic link, or a directory with everything under it.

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

   > mapErr display (removeTree "")
   Err "removeTree: the path is empty"
   > mapErr display (removeTree "/")
   Err "removeTree: refusing the root directory"
   > mapErr display (removeTree "tmp/x")
   Err "removeTree: tmp/x is not an absolute path"
   > mapErr display (removeTree "/tmp/../x")
   Err "removeTree: /tmp/../x has a . or .. component"
   > removeTree "/tmp/medaka-doctest-no-such-tree"
   Ok () -}
export
removeTree : String -> <FileRead, FileWrite> Result IoError Unit
removeTree path = match treeRefusal path
  Some why => Err (new InvalidInput "removeTree: \{why}")
  None => removeEntry path

treeRefusal : String -> Option String
treeRefusal path =
  if path == "" then
    Some "the path is empty"
  else if not (startsWith "/" path) then
    Some "\{path} is not an absolute path"
  else if isEmpty (segments path) then
    Some "refusing the root directory"
  else if any (part => part == "." || part == "..") (segments path) then
    Some "\{path} has a . or .. component"
  else
    None

-- A missing entry is already removed, at whichever step it is found missing:
-- another process may remove it during the walk.
removeEntry : String -> <FileRead, FileWrite> Result IoError Unit
removeEntry path = match removeFound path
  Err e if e.kind == NotFound => Ok ()
  answer => answer

-- A link is removed itself, whatever it points at.
removeFound : String -> <FileRead, FileWrite> Result IoError Unit
removeFound path = match isSymlink path
  Err e => if errCode e == "ENOENT" then Ok () else Err (fromHostTextAt path e)
  Ok True => removeFile path
  Ok False => match stat path
    Err e => if e.kind == NotFound then Ok () else Err e
    Ok st => if st.isDir then removeDirTree path else removeFile path

removeDirTree : String -> <FileRead, FileWrite> Result IoError Unit
removeDirTree path = do
  () <- grantOwner path
  names <- listDir path
  () <- removeEntries path names
  mapErr (leftBehind path names) (Host.removeDirRaw path)

-- A name that is not UTF-8 is listed with U+FFFD for its bad bytes. The path
-- that spells is not the entry, which therefore read as already removed and
-- is what keeps the directory from being removed.
leftBehind : String -> List String -> String -> IoError
leftBehind path names e = match filter (contains "\u{fffd}") names
  name :: _ =>
    if errCode e == "ENOTEMPTY" || errCode e == "EEXIST" then
      newAt
        (join path name)
        InvalidData
        "the name of this entry is not UTF-8, so no path names it and it is left in place"
    else
      fromHostTextAt path e
  [] => fromHostTextAt path e

removeEntries : String ->
  List String ->
  <FileRead, FileWrite> Result IoError Unit
removeEntries _ [] = Ok ()
removeEntries dir (name :: rest) = do
  () <- removeEntry (join dir name)
  removeEntries dir rest

-- The owner needs read, write and search on a directory to empty it.
grantOwner : String -> <FileRead, FileWrite> Result IoError Unit
grantOwner path = do
  mode <- fileMode path
  if bitAnd mode 0o700 == 0o700 then
    Ok ()
  else
    setFileMode path (bitOr mode 0o700)

{- | Runs `body` with the path of a new, empty directory, removes the directory
   and everything `body` left in it, and returns what `body` returned.

   The directory is made as `makeTempDir` makes it, with a name that starts
   with `prefix`, and is removed as `removeTree` removes a tree, so a link in
   it is removed and not followed. The result is `Err` when the directory
   cannot be made or cannot be removed. A `body` that returns an `Err` of its
   own still has its directory removed, and the `Err` is the `Ok` value.

   > withTempDir "medaka-doctest-" (dir => startsWith "/" dir)
   Ok True
   > withTempDir "medaka-doctest-" (dir => fileExists dir)
   Ok True -}
export
withTempDir : String ->
  (String -> <e> a) ->
  <FileRead, FileWrite | e> Result IoError a
withTempDir prefix body = do
  dir <- mapErr fromHostText (makeTempDir prefix)
  let value = body dir
  () <- removeTree dir
  Ok value

{- | The files whose paths match the glob `pattern`, in plain string order.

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

   > mapErr (e => e.kind) (glob "stdlib/no-such-glob-doctest-dir/*.mdk")
   Err NotFound
   > glob "no-such-glob-doctest-file"
   Ok [] -}
export
glob : String -> <FileRead> Result IoError (List String)
glob pattern =
  let dirs = endsWith "/" pattern
  match wildcardIndex pattern
    None => match stat pattern
      Ok st =>
        Ok (if (if dirs then st.isDir else st.isFile) then [pattern] else [])
      Err _ => Ok []
    Some i =>
      let prefix = dirPrefix (take i pattern)
      let prefixDir = if prefix == "/" then "/" else "\{prefix}/"
      let own =
        if dirs && prefix /= "" && matchGlob pattern prefixDir then
          [prefixDir]
        else
          []
      map
        (paths =>
          own ++ filter (matchGlob pattern) (map (dropDotSlash prefix) paths))
        (walkFilesTo
          (if dirs then FilesAndDirs else FilesOnly)
          (globLevels prefix pattern)
          (globSkip dirs prefix pattern)
          (if prefix == "" then "." else prefix))

-- How many directory levels below the prefix a match can lie: the pattern's
-- segments past the prefix's, or unbounded (-1) when a segment is `**`.
globLevels : String -> String -> Int
globLevels prefix pattern =
  if any (== "**") (segments pattern) then
    -1
  else
    length (segments pattern) - length (segments prefix)

-- A dot directory is left unentered when nothing below it can match, and,
-- for a directory pattern, when it does not match itself.
globSkip : Bool -> String -> String -> String -> Bool
globSkip dirs prefix pattern full =
  let rel = dropDotSlash prefix full
  isDotName (segments rel)
    && not (globReaches pattern rel)
    && not (dirs && matchGlob pattern "\{rel}/")

-- Whether some path strictly below the directory `dir` can match `pattern`.
-- `**` does not pass through a dot directory, so `globSkip` leaves such a
-- directory unentered when this is False for it. Each non-`**` segment is
-- matched by `matchGlob` on that one segment alone.
globReaches : String -> String -> Bool
globReaches pattern dir = reachSegments (segments pattern) (segments dir)

reachSegments : List String -> List String -> Bool
reachSegments [] [] = False
reachSegments (_ :: _) [] = True
reachSegments [] (_ :: _) = False
reachSegments ("**" :: ps) (d :: ds) =
  reachSegments ps (d :: ds)
    || not (startsWith "." d) && reachSegments ("**" :: ps) ds
reachSegments (p :: ps) (d :: ds) = matchGlob p d && reachSegments ps ds

isDotName : List String -> Bool
isDotName segs = match last segs
  None => False
  Some name => startsWith "." name

wildcardIndex : String -> Option Int
wildcardIndex s = match (indexOf "*" s, indexOf "?" s)
  (Some a, Some b) => Some (min a b)
  (Some a, None) => Some a
  (None, b) => b

-- The directory part of a wildcard-free head: up to its last `/`, `"/"` when
-- that `/` is the first character, and `""` when there is none.
dirPrefix : String -> String
dirPrefix head = match lastIndexOf "/" head
  None => ""
  Some 0 => "/"
  Some j => take j head

-- A walk from `"."` reports `./a`; the pattern reads `a`.
dropDotSlash : String -> String -> String
dropDotSlash prefix p =
  if prefix == "" && startsWith "./" p then drop 2 p else p

filesOnly : List String -> <FileRead> Result IoError (List String)
filesOnly [] = Ok []
filesOnly (p :: rest) = match isFile p
  Err e => Err e
  Ok True => map (p :: _) (filesOnly rest)
  Ok False => filesOnly rest

{- | Every regular file under `root`, depth first, at every level, or `Err`
   when there are none.

   `walkDir` with directories filtered out; `fixtureFilesIn` is the one that
   does not recurse. A directory that reads cleanly but holds no files is an
   `Err`, so a test that iterates over a fixture directory cannot pass by
   iterating over nothing. Every result is a path under `root`.

   > fixtureFiles "stdlib/no-such-fixture-doctest-dir"
   Err "ENOENT: stdlib/no-such-fixture-doctest-dir: No such file or directory"
   > map (all (contains "/effect_set_fixtures/")) (fixtureFiles "test/effect_set_fixtures")
   Ok True -}
export
fixtureFiles : String -> <FileRead> Result String (List String)
fixtureFiles root = do
  paths <- mapErr toHostText (walkDir root)
  nonEmptyFiles root paths

-- The regular files among `paths`, each a path under `root`, or the floor `Err`.
nonEmptyFiles : String -> List String -> <FileRead> Result String (List String)
nonEmptyFiles root paths = match filesOnly paths
  Err e => Err (toHostText e)
  Ok [] => Err "ENOENT: \{root}: no fixture files found"
  Ok fs => Ok fs

{- | The regular files directly in `root`, in plain string order, or `Err`
   when there are none.

   Not recursive: a subdirectory and what it holds are left out, and
   `fixtureFiles` is the one that recurses. A directory that reads cleanly but
   holds no files is an `Err`, as for `fixtureFiles`. Every result is `root`
   joined with a file's name.

   > fixtureFilesIn "stdlib/no-such-fixture-doctest-dir"
   Err "ENOENT: stdlib/no-such-fixture-doctest-dir: No such file or directory" -}
export
fixtureFilesIn : String -> <FileRead> Result String (List String)
fixtureFilesIn root = do
  names <- mapErr toHostText (listDir root)
  nonEmptyFiles root (sort (map (join root) names))

dirsOnly : List String -> <FileRead> Result IoError (List String)
dirsOnly [] = Ok []
dirsOnly (p :: rest) = match isDir p
  Err e => Err e
  Ok True => map (p :: _) (dirsOnly rest)
  Ok False => dirsOnly rest

{- | Every top-level subdirectory of `root`, or `Err` when there are none.

   Not recursive. For a corpus where each fixture is a whole directory
   rather than a single file; `fixtureFiles` filters directories out. A
   directory with no subdirectories is an `Err`, as for `fixtureFiles`.
   Every result is a path under `root`.

   > fixtureDirs "stdlib/no-such-fixture-doctest-dir"
   Err "ENOENT: stdlib/no-such-fixture-doctest-dir: No such file or directory"
   > map (all (contains "/import_order_fixtures/")) (fixtureDirs "test/import_order_fixtures")
   Ok True -}
export
fixtureDirs : String -> <FileRead> Result String (List String)
fixtureDirs root = do
  names <- mapErr toHostText (listDir root)
  match dirsOnly (map (join root) names)
    Err e => Err (toHostText e)
    Ok [] => Err "ENOENT: \{root}: no fixture directories found"
    Ok ds => Ok ds

{- | `Ok` when `units` has exactly `want` elements, otherwise an `Err`
   naming both counts.

   A floor for a corpus with no roster to check against: it catches a
   corpus that grew or shrank, but not which unit changed. When a roster
   exists, `test_process.unrosteredUnits` and `test_process.missingUnits`
   say which.

   > expectUnitCount 2 ["a", "b"]
   Ok ()
   > expectUnitCount 3 ["a", "b"]
   Err "expected 3 units, found 2" -}
export
expectUnitCount : Int -> List a -> Result String Unit
expectUnitCount want units =
  let got = length units
  if got == want then
    Ok ()
  else
    Err "expected \{intToString want} units, found \{intToString got}"

-- ── Instance laws ────────────────────────────────────────────────────────────
-- `FileStat` is a plain record of four immutable fields, so derived `Eq` is
-- field-wise structural equality.  The externs above do not run under the
-- interpreter, so the laws are stated over hand-built records rather than over
-- a real `stat` call.

-- LAW: derived `Eq FileStat` is reflexive and discriminates on EVERY field --
-- a derived instance that silently ignored a field would still be reflexive,
-- so both halves are needed.
-- The prop pins the result of `==` itself (the `== False` form is the subject); a `not` or `/=` rewrite would exercise another path.
-- lint-disable-next-line rule-bool-simplify
prop "Eq FileStat is reflexive and field-discriminating" (n : Int) (b : Bool) =
  let base = FileStat {
    size = n,
    isDir = b,
    isFile = not b,
    mtime = intToFloat n,
  }
  base == base
    && base == FileStat { base | size = n + 1 } == False
    && base == FileStat { base | isDir = not b } == False
    && base == FileStat { base | isFile = b } == False
    && base == FileStat { base | mtime = intToFloat n + 1.0 } == False

-- LAW: derived `Debug FileStat` renders every field, so two records that
-- differ anywhere render differently (and equal records render identically).
-- The prop pins the result of `==` itself (the `== False` form is the subject); a `not` or `/=` rewrite would exercise another path.
-- lint-disable-next-line rule-bool-simplify
prop "Debug FileStat separates records that Eq separates" (n : Int) (b : Bool) =
  let x = FileStat { size = n, isDir = b, isFile = not b, mtime = intToFloat n }
  let y = FileStat { x | size = n + 1 }
  debug x
      == debug FileStat {
        size = n,
        isDir = b,
        isFile = not b,
        mtime = intToFloat n,
      }
    && debug x == debug y == False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "toArray" false))))
(DUse false (UseGroup ("core") ((mem "Result" true))))
(DUse false (UseGroup ("file_mode") ((mem "ownerOnlyMode" false))))
(DUse false (UseAlias ("fs_host") "Host"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "fromHostText" false) (mem "fromHostTextAt" false) (mem "new" false) (mem "newAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "dirname" false) (mem "join" false) (mem "matchGlob" false) (mem "segments" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "drop" false) (mem "endsWith" false) (mem "indexOf" false) (mem "lastIndexOf" false) (mem "split" false) (mem "splitLines" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "take" false))))
(DTypeSig true "readFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "readFile" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.readFileRaw") (EVar "path"))))
(DTypeSig true "readFileBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))
(DFunDef false "readFileBytes" ((PVar "path")) (EApp (EApp (EVar "map") (EVar "fromArrayAssumeByteDomain")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.readFileBytesRaw") (EVar "path")))))
(DTypeSig true "readLines" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readLines" ((PVar "path")) (EApp (EApp (EVar "map") (EVar "splitLines")) (EApp (EVar "readFile") (EVar "path"))))
(DUse true (UseGroup ("file_mode") ((mem "writeFilePrivate" false))))
(DTypeSig true "writeFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "writeFile" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.writeFileRaw") (EVar "path")) (EVar "text"))))
(DTypeSig true "writeFileBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "writeFileBytes" ((PVar "path") (PVar "content")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.writeFileBytesRaw") (EVar "path")) (EApp (EVar "toArray") (EVar "content")))))
(DTypeSig true "appendFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "appendFile" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.appendFileRaw") (EVar "path")) (EVar "text"))))
(DTypeSig true "listDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "listDir" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.listDirRaw") (EVar "path"))))
(DTypeSig true "makeDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "makeDir" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.makeDirRaw") (EVar "path"))))
(DTypeSig true "removeFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeFile" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.removeFileRaw") (EVar "path"))))
(DTypeSig true "removeDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeDir" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.removeDirRaw") (EVar "path"))))
(DTypeSig true "rename" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "rename" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "moveError") (EVar "src")) (EVar "dst"))) (EApp (EApp (EVar "Host.renameRaw") (EVar "src")) (EVar "dst"))))
(DTypeSig true "renameLink" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "renameLink" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "moveError") (EVar "src")) (EVar "dst"))) (EApp (EApp (EVar "Host.renameLinkRaw") (EVar "src")) (EVar "dst"))))
(DTypeSig false "moveError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "moveError" ((PVar "src") (PVar "dst") (PVar "e")) (EIf (EApp (EApp (EVar "refuses") (EVar "dst")) (EFieldAccess (EApp (EVar "fromHostText") (EVar "e")) "message")) (EApp (EApp (EVar "fromHostTextAt") (EVar "dst")) (EVar "e")) (EApp (EApp (EVar "fromHostTextAt") (EVar "src")) (EVar "e"))))
(DTypeSig false "refuses" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "refuses" ((PVar "path") (PVar "message")) (EApp (EApp (EVar "any") (ELam ((PVar "said")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))) (EVar "message")))) (EListLit (ELit (LString "is outside the granted authority")) (ELit (LString "cannot be resolved to a real path")) (ELit (LString "resolves through a name that is not UTF-8")))))
(DTypeSig true "canonicalizePath" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "canonicalizePath" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.canonicalizePathRaw") (EVar "path"))))
(DTypeSig true "readLink" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "readLink" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.readLinkRaw") (EVar "path"))))
(DTypeSig true "createSymlink" (TyFun (TyNamed "target" (TyCon "String")) (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "createSymlink" ((PVar "target") (PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.createSymlinkRaw") (EVar "target")) (EVar "path"))))
(DTypeSig true "fileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))
(DFunDef false "fileMode" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.fileModeRaw") (EVar "path"))))
(DTypeSig true "setFileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "setFileMode" ((PVar "path") (PVar "mode")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.setFileModeRaw") (EVar "path")) (EVar "mode"))))
(DTypeSig true "setModifiedTime" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Float") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "setModifiedTime" ((PVar "path") (PVar "seconds")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.setModifiedTimeRaw") (EVar "path")) (EVar "seconds"))))
(DTypeSig true "fsync" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "fsync" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.fsyncRaw") (EVar "path"))))
(DData Public "FileStat" () ((variant "FileStat" (ConNamed (field "size" (TyCon "Int")) (field "isDir" (TyCon "Bool")) (field "isFile" (TyCon "Bool")) (field "mtime" (TyCon "Float"))))) ())
(DImpl true "Eq" ((TyCon "FileStat")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FileStat" ((rf "size" (PVar "$der$a0")) (rf "isDir" (PVar "$der$a1")) (rf "isFile" (PVar "$der$a2")) (rf "mtime" (PVar "$der$a3"))) false) (PRec "FileStat" ((rf "size" (PVar "$der$b0")) (rf "isDir" (PVar "$der$b1")) (rf "isFile" (PVar "$der$b2")) (rf "mtime" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "FileStat")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FileStat" ((rf "size" (PVar "$der$a0")) (rf "isDir" (PVar "$der$a1")) (rf "isFile" (PVar "$der$a2")) (rf "mtime" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FileStat {")) (ELit (LString " size = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", isDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", isFile = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mtime = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "stat" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "FileStat")))))
(DFunDef false "stat" ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "sz") (PVar "d") (PVar "f") (PVar "m"))) (ERecordCreate "FileStat" ((fa "size" (EVar "sz")) (fa "isDir" (EVar "d")) (fa "isFile" (EVar "f")) (fa "mtime" (EVar "m")))))) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "p"))) (EApp (EVar "statFile") (EVar "p")))))
(DTypeSig true "isDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bool")))))
(DFunDef false "isDir" ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "isDir"))) (EApp (EVar "stat") (EVar "p"))))
(DTypeSig true "isFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bool")))))
(DFunDef false "isFile" ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "isFile"))) (EApp (EVar "stat") (EVar "p"))))
(DTypeSig true "fileSize" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))
(DFunDef false "fileSize" ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "size"))) (EApp (EVar "stat") (EVar "p"))))
(DData Public "FileKind" () ((variant "RegularFile" (ConPos)) (variant "Directory" (ConPos)) (variant "SymbolicLink" (ConPos)) (variant "SpecialFile" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FileKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegularFile") (PCon "RegularFile")) () (EVar "True")) (arm (PTuple (PCon "Directory") (PCon "Directory")) () (EVar "True")) (arm (PTuple (PCon "SymbolicLink") (PCon "SymbolicLink")) () (EVar "True")) (arm (PTuple (PCon "SpecialFile") (PCon "SpecialFile")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FileKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RegularFile") () (ELit (LString "RegularFile"))) (arm (PCon "Directory") () (ELit (LString "Directory"))) (arm (PCon "SymbolicLink") () (ELit (LString "SymbolicLink"))) (arm (PCon "SpecialFile") () (ELit (LString "SpecialFile")))))))
(DTypeSig true "entryKind" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "FileKind")))))
(DFunDef false "entryKind" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "isSymlink") (EVar "path")))) (ELam ((PVar "link")) (EIf (EVar "link") (EApp (EVar "Ok") (EVar "SymbolicLink")) (EApp (EApp (EVar "map") (EVar "kindOfStat")) (EApp (EVar "stat") (EVar "path")))))))
(DTypeSig false "kindOfStat" (TyFun (TyCon "FileStat") (TyCon "FileKind")))
(DFunDef false "kindOfStat" ((PVar "st")) (EIf (EFieldAccess (EVar "st") "isDir") (EVar "Directory") (EIf (EFieldAccess (EVar "st") "isFile") (EVar "RegularFile") (EIf (EVar "otherwise") (EVar "SpecialFile") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "findProgram" (TyFun (TyCon "String") (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProgram" ((PVar "name")) (EIf (EBinOp "==" (EVar "name") (ELit (LString ""))) (EVar "None") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "name")) (EIf (EApp (EVar "isProgramFile") (EVar "name")) (EApp (EVar "Some") (EVar "name")) (EVar "None")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "name")) (EApp (EApp (EVar "programIn") (ELit (LString "."))) (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "getEnv") (ELit (LString "PATH")))) (ELam ((PVar "searchPath")) (EApp (EApp (EVar "firstProgram") (EVar "name")) (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "searchPath")))))))))
(DTypeSig false "isProgramFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Bool"))))
(DFunDef false "isProgramFile" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "True") PWild)) () (EMatch (EApp (EVar "Host.fileModeRaw") (EVar "path")) (arm (PCon "Ok" (PVar "mode")) () (EBinOp "/=" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 73))) (ELit (LInt 0)))) (arm (PCon "Err" PWild) () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "firstProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstProgram" (PWild (PList)) (EVar "None"))
(DFunDef false "firstProgram" ((PVar "name") (PCons (PVar "dir") (PVar "rest"))) (EMatch (EApp (EApp (EVar "programIn") (EVar "dir")) (EVar "name")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EVar "firstProgram") (EVar "name")) (EVar "rest")))))
(DTypeSig false "programIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "programIn" ((PVar "dir") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "absoluteDir") (EVar "dir"))) (ELam ((PVar "base")) (ELet false (PVar "candidate") (EApp (EApp (EVar "join") (EVar "base")) (EVar "name")) (EIf (EApp (EVar "isProgramFile") (EVar "candidate")) (EApp (EVar "Some") (EVar "candidate")) (EVar "None"))))))
(DTypeSig false "absoluteDir" (TyFun (TyCon "String") (TyEffect ("Env") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "absoluteDir" ((PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EApp (EVar "Some") (EVar "dir")) (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "here")) () (EApp (EVar "Some") (EIf (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EVar "here") (EApp (EApp (EVar "join") (EVar "here")) (EVar "dir"))))))))
(DTypeSig true "createNew" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bool")))))
(DFunDef false "createNew" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "False"))))
(DTypeSig true "copyFile" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileRead" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "copyFile" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "copyError") (EVar "src")) (EVar "dst"))) (EApp (EApp (EVar "copyFileRaw") (EVar "src")) (EVar "dst"))))
(DTypeSig false "copyError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "copyError" ((PVar "src") (PVar "dst") (PVar "e")) (EBlock (DoLet false false (PVar "read") (EApp (EVar "fromHostText") (EVar "e"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "src"))) (ELit (LString ": ")))) (EFieldAccess (EVar "read") "message")) (EApp (EApp (EVar "refuses") (EVar "src")) (EFieldAccess (EVar "read") "message"))) (EApp (EApp (EVar "fromHostTextAt") (EVar "src")) (EVar "e")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": ")))) (EFieldAccess (EVar "read") "message")) (EApp (EApp (EVar "refuses") (EVar "dst")) (EFieldAccess (EVar "read") "message"))) (EApp (EApp (EVar "fromHostTextAt") (EVar "dst")) (EVar "e")) (EVar "read"))))))
(DTypeSig true "editFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyEffect ((atom "FileRead" (name "path")) (atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "editFile" ((PVar "path") (PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "newAt") (EVar "path")) (EVar "InvalidData"))) (EApp (EVar "f") (EVar "text")))) (ELam ((PVar "edited")) (EIf (EBinOp "==" (EVar "edited") (EVar "text")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "edited"))))))))
(DTypeSig true "editFiles" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "editFiles" ((PVar "edits")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planEdits") (EVar "edits")) (EListLit))) (ELam ((PVar "planned")) (EApp (EVar "writeChanged") (EVar "planned")))))
(DData Private "Planned" () ((variant "Planned" (ConNamed (field "file" (TyCon "String")) (field "path" (TyCon "String")) (field "before" (TyCon "String")) (field "after" (TyCon "String"))))) ())
(DTypeSig false "planEdits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "Planned")) (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "Planned")))))))
(DFunDef false "planEdits" ((PList) (PVar "done")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "done"))))
(DFunDef false "planEdits" ((PCons (PTuple (PVar "path") (PVar "f")) (PVar "rest")) (PVar "done")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "canonicalizePath") (EVar "path"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "plannedFor") (EVar "file")) (EVar "path")) (EVar "done"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "newAt") (EVar "path")) (EVar "InvalidData"))) (EApp (EVar "f") (EFieldAccess (EVar "entry") "after")))) (ELam ((PVar "after")) (EApp (EApp (EVar "planEdits") (EVar "rest")) (EApp (EApp (EVar "replacePlanned") (ERecordUpdate (EVar "entry") ((fa "after" (EVar "after"))))) (EVar "done"))))))))))
(DTypeSig false "plannedFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Planned")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Planned")))))))
(DFunDef false "plannedFor" ((PVar "file") (PVar "path") (PVar "done")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "file") (EVar "file")))) (EVar "done")) (arm (PCon "Some" (PVar "entry")) () (EApp (EVar "Ok") (EVar "entry"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ERecordCreate "Planned" ((fa "file" (EVar "file")) (fa "path" (EVar "path")) (fa "before" (EVar "text")) (fa "after" (EVar "text")))))) (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig false "replacePlanned" (TyFun (TyCon "Planned") (TyFun (TyApp (TyCon "List") (TyCon "Planned")) (TyApp (TyCon "List") (TyCon "Planned")))))
(DFunDef false "replacePlanned" ((PVar "entry") (PVar "done")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "file") (EFieldAccess (EVar "entry") "file")))) (EVar "done")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EIf (EBinOp "==" (EFieldAccess (EVar "p") "file") (EFieldAccess (EVar "entry") "file")) (EVar "entry") (EVar "p")))) (EVar "done")) (EBinOp "::" (EVar "entry") (EVar "done"))))
(DTypeSig false "writeChanged" (TyFun (TyApp (TyCon "List") (TyCon "Planned")) (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "writeChanged" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeChanged" ((PCons (PVar "entry") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EFieldAccess (EVar "entry") "after") (EFieldAccess (EVar "entry") "before")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "entry") "path")) (EFieldAccess (EVar "entry") "after")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "writeChanged") (EVar "rest")))))))
(DTypeSig true "copyTree" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "copyTree" ((PVar "src") (PVar "dst")) (EIf (EBinOp "||" (EBinOp "==" (EVar "src") (ELit (LString ""))) (EBinOp "==" (EVar "dst") (ELit (LString "")))) (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "NotFound")) (ELit (LString "copyTree: empty path")))) (EIf (EBinOp "||" (EApp (EVar "fileExists") (EVar "dst")) (EApp (EVar "listedInParent") (EVar "dst"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "dst")) (EVar "AlreadyExists")) (ELit (LString "already exists")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stat") (EVar "src"))) (ELam ((PVar "st")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "st") "isDir")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "src")) (EVar "NotADirectory")) (ELit (LString "not a directory")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EVar "FilesAndDirs")) (EUnOp "-" (ELit (LInt 1)))) (ELam (PWild) (EVar "False"))) (EVar "src"))) (ELam ((PVar "dirs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "walkFiles") (EVar "src"))) (ELam ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "makeDirAll") (EVar "dst"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "copyEntries") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "src")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "src"))))) (ELit (LString "/")))) (EVar "dst")) (EBinOp "++" (EVar "dirs") (EVar "files")))))))))))))))))
(DTypeSig false "listedInParent" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Bool"))))
(DFunDef false "listedInParent" ((PVar "path")) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "withoutTrailingSlashes") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "Host.listDirRaw") (EApp (EVar "dirname") (EVar "bare"))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EVar "elem") (EApp (EVar "basename") (EVar "bare"))) (EVar "names"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DTypeSig false "withoutTrailingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutTrailingSlashes" ((PVar "path")) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "shorter")) () (EApp (EVar "withoutTrailingSlashes") (EVar "shorter"))) (arm (PCon "None") () (EVar "path"))))
(DTypeSig false "copyEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "copyEntries" ((PVar "prefix") (PVar "dst") (PVar "entries0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "entry") (PVar "rest"))) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "optionOr") (EVar "entry")) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "entry")))) (DoExpr (EMatch (EApp (EApp (EVar "copyEntry") (EVar "entry")) (EApp (EApp (EVar "join") (EVar "dst")) (EVar "rel"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "entries0"))))
(DTypeSig false "copyEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "copyEntry" ((PVar "from") (PVar "to")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "from")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (EVar "to")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "to")))) (DoExpr (EApp (EVar "makeDir") (EVar "dir")))) (EApp (EApp (EVar "copyFile") (EVar "from")) (EVar "to"))))
(DTypeSig true "errCode" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "errCode" ((PVar "e")) (EBlock (DoLet false false (PVar "read") (EApp (EVar "fromHostText") (EVar "e"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "read") "message") (EVar "e")) (ELit (LString "")) (EFieldAccess (EVar "read") "code")))))
(DTypeSig false "entryError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "entryError" ((PVar "full") (PVar "e")) (EApp (EApp (EVar "unspeakable") (EVar "full")) (EApp (EApp (EVar "fromHostTextAt") (EVar "full")) (EVar "e"))))
(DTypeSig false "unspeakable" (TyFun (TyCon "String") (TyFun (TyCon "IoError") (TyCon "IoError"))))
(DFunDef false "unspeakable" ((PVar "full") (PVar "e")) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "�"))) (EVar "full")) (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "NotFound"))) (EApp (EApp (EApp (EVar "newAt") (EVar "full")) (EVar "InvalidData")) (ELit (LString "the name of this entry is not UTF-8, so no path names it"))) (EVar "e")))
(DTypeSig true "replaceDurably" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "replaceDurably" ((PVar "staged") (PVar "target") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "staged"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EApp (EVar "keptMode") (EVar "target"))) (EVar "content")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "commitStaged") (EVar "staged")) (EVar "target")))))))
(DTypeSig true "replaceDurablyBytes" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bytes") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "replaceDurablyBytes" ((PVar "staged") (PVar "target") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "staged"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EApp (EVar "keptMode") (EVar "target"))) (ELit (LString ""))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "staged"))) (EApp (EApp (EVar "Host.writeFileBytesRaw") (EVar "staged")) (EApp (EVar "toArray") (EVar "content"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "commitStaged") (EVar "staged")) (EVar "target")))))))))))
(DTypeSig false "commitStaged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "commitStaged" ((PVar "staged") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fsync") (EVar "staged"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "renameError") (EVar "staged")) (EVar "target"))) (EApp (EApp (EVar "Host.renameRaw") (EVar "staged")) (EVar "target")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (ELet false (PVar "dir") (EApp (EVar "dirname") (EVar "target")) (EApp (EVar "fsync") (EVar "dir"))))))))))))
(DTypeSig false "renameError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "renameError" ((PVar "staged") (PVar "target") (PVar "e")) (EApp (EApp (EVar "about") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "staged"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EVar "e")))
(DTypeSig false "about" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "about" ((PVar "subject") (PVar "e")) (EBlock (DoLet false false (PVar "read") (EApp (EVar "fromHostText") (EVar "e"))) (DoExpr (ERecordUpdate (EVar "read") ((fa "subject" (EApp (EVar "Some") (EVar "subject"))) (fa "message" (EApp (EVar "textAfterLastColon") (EFieldAccess (EVar "read") "message"))))))))
(DTypeSig false "textAfterLastColon" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "textAfterLastColon" ((PVar "rest")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString ": "))) (EVar "rest")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "rest"))) (arm (PCon "None") () (EVar "rest"))))
(DTypeSig false "keptMode" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Int"))))
(DFunDef false "keptMode" ((PVar "target")) (EMatch (EApp (EVar "Host.fileModeRaw") (EVar "target")) (arm (PCon "Ok" (PVar "mode")) () (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 511)))) (arm (PCon "Err" PWild) () (EVar "ownerOnlyMode"))))
(DTypeSig true "makeDirAll" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "makeDirAll" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "about") (EVar "path"))) (EApp (EVar "makeDirs") (EVar "path"))))
(DTypeSig false "makeDirs" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "makeDirs" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EBinOp "==" (EVar "path") (ELit (LString ".")))) (EBinOp "==" (EVar "path") (ELit (LString "/")))) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "Host.makeDirRaw") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "errCode") (EVar "e")) (arm (PLit (LString "EEXIST")) () (EApp (EApp (EVar "existingDir") (EVar "path")) (EVar "e"))) (arm (PLit (LString "ENOENT")) () (EMatch (EApp (EVar "makeDirs") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "Host.makeDirRaw") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e2")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e2")) (ELit (LString "EEXIST"))) (EApp (EApp (EVar "existingDir") (EVar "path")) (EVar "e2")) (EApp (EVar "Err") (EVar "e2")))))) (arm (PCon "Err" (PVar "pe")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "pe")) (ELit (LString "EEXIST"))) (EApp (EVar "Err") (EVar "e")) (EApp (EVar "Err") (EVar "pe")))))) (arm PWild () (EApp (EVar "Err") (EVar "e"))))))))
(DTypeSig false "existingDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "existingDir" ((PVar "path") (PVar "e")) (EMatch (EApp (EVar "isDir") (EVar "path")) (arm (PCon "Ok" (PCon "True")) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig true "makeDirAllDurably" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "makeDirAllDurably" ((PVar "path")) (EMatch (EApp (EVar "durableWalk") (EVar "path")) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PCon "Unmade" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Err" (PCon "Unflushed" (PVar "e"))) () (EApp (EVar "Err") (EVar "e")))))
(DData Private "DurableErr" () ((variant "Unmade" (ConPos (TyCon "IoError"))) (variant "Unflushed" (ConPos (TyCon "IoError")))) ())
(DTypeSig false "durableWalk" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "DurableErr")) (TyCon "Unit")))))
(DFunDef false "durableWalk" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EBinOp "==" (EVar "path") (ELit (LString ".")))) (EBinOp "==" (EVar "path") (ELit (LString "/")))) (EBinOp "==" (EApp (EVar "isDir") (EVar "path")) (EApp (EVar "Ok") (EVar "True")))) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "durableWalk") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "makeDirAll") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "Host.fsyncRaw") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unflushed") (EApp (EApp (EVar "fromHostTextAt") (EApp (EVar "dirname") (EVar "path"))) (EVar "e"))))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (ELit LUnit))))))) (arm (PCon "Err" (PCon "Unflushed" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "Unflushed") (EVar "e")))) (arm (PCon "Err" (PCon "Unmade" (PVar "pe"))) () (EMatch (EApp (EVar "makeDirAll") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "pe")))))))))
(DTypeSig true "walkDir" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkDir" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listDir") (EVar "root"))) (ELam ((PVar "entries")) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "entries")))))
(DTypeSig false "walkEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkEntries" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "walkEntries" ((PVar "root") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EMatch (EApp (EVar "Host.listDirRaw") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "subs")) () (EMatch (EApp (EApp (EVar "walkEntries") (EVar "full")) (EVar "subs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "inner")) () (EApp (EApp (EVar "map") (ELam ((PVar "after")) (EBinOp "::" (EVar "full") (EBinOp "++" (EVar "inner") (EVar "after"))))) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "rest"))))))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "rest")))))))))
(DTypeSig true "walkFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkFiles" ((PVar "root")) (EApp (EApp (EVar "walkFilesSkipping") (ELam (PWild) (EVar "False"))) (EVar "root")))
(DTypeSig true "walkFilesSkipping" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkFilesSkipping" ((PVar "skip") (PVar "root")) (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EVar "FilesOnly")) (EUnOp "-" (ELit (LInt 1)))) (EVar "skip")) (EVar "root")))
(DData Private "WalkKind" () ((variant "FilesOnly" (ConPos)) (variant "FilesAndDirs" (ConPos))) ())
(DTypeSig false "listsDirs" (TyFun (TyCon "WalkKind") (TyCon "Bool")))
(DFunDef false "listsDirs" ((PCon "FilesOnly")) (EVar "False"))
(DFunDef false "listsDirs" ((PCon "FilesAndDirs")) (EVar "True"))
(DTypeSig false "walkFilesTo" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "walkFilesTo" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root")) (EMatch (EApp (EVar "Host.listDirRaw") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "root")) (EVar "e")))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EApp (EApp (EVar "walkDirSorted") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EVar "root")) (EVar "names")))))
(DTypeAlias false "WalkEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyCon "Bool")))
(DTypeSig false "collectEntries" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "WalkEntry"))))))))))
(DFunDef false "collectEntries" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root") (PVar "names0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "unspeakable") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EIf (EBinOp "||" (EApp (EVar "skip") (EVar "full")) (EBinOp "&&" (EBinOp "==" (EVar "levels") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EVar "listsDirs") (EVar "kind"))))) (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EVar "True")) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))) (EIf (EFieldAccess (EVar "st") "isFile") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EVar "False")) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "names0"))))
(DTypeSig false "walkDirSorted" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "walkDirSorted" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root") (PVar "names")) (EBlock (DoLet false false (PVar "collected") (EApp (EApp (EApp (EApp (EApp (EVar "collectEntries") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EVar "root")) (EVar "names"))) (DoExpr (EMatch (EVar "collected") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EVar "walkSorted") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EVar "entries"))))))))
(DTypeSig false "walkSorted" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "WalkEntry")) (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "walkSorted" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PTuple PWild (PVar "full") (PVar "isDirectory")) (PVar "rest"))) (EIf (EVar "isDirectory") (EIf (EBinOp "&&" (EApp (EVar "listsDirs") (EVar "kind")) (EBinOp "==" (EVar "levels") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString "/"))) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest"))) (EMatch (EApp (EVar "Host.listDirRaw") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "subs")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "walkDirSorted") (EVar "kind")) (EApp (EVar "belowLevel") (EVar "levels"))) (EVar "skip")) (EVar "full")) (EVar "subs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "inner")) () (EBlock (DoLet false false (PVar "here") (EIf (EApp (EVar "listsDirs") (EVar "kind")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString "/"))) (EVar "inner")) (EVar "inner"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "here") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))))) (EIf (EApp (EVar "listsDirs") (EVar "kind")) (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "belowLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "belowLevel" ((PVar "levels")) (EIf (EBinOp "<" (EVar "levels") (ELit (LInt 0))) (EVar "levels") (EBinOp "-" (EVar "levels") (ELit (LInt 1)))))
(DTypeSig true "walkFilesLenient" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError"))))))
(DFunDef false "walkFilesLenient" ((PVar "root")) (EApp (EApp (EVar "walkFilesLenientSkipping") (ELam (PWild) (EVar "False"))) (EVar "root")))
(DTypeSig true "walkFilesLenientSkipping" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError")))))))
(DFunDef false "walkFilesLenientSkipping" ((PVar "skip") (PVar "root")) (EMatch (EApp (EVar "Host.listDirRaw") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (ETuple (EListLit) (EListLit (EApp (EApp (EVar "fromHostTextAt") (EVar "root")) (EVar "e"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "lenientDir") (EVar "skip")) (EVar "root")) (EVar "names")))))
(DData Private "LenientKind" () ((variant "LenientFile" (ConPos)) (variant "LenientDir" (ConPos)) (variant "LenientBad" (ConPos (TyCon "IoError"))) (variant "LenientSkip" (ConPos))) ())
(DTypeAlias false "LenientEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyCon "LenientKind")))
(DTypeSig false "lenientKind" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "LenientKind"))))
(DFunDef false "lenientKind" ((PVar "full")) (EMatch (EApp (EVar "isSymlink") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "LenientBad") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "linked")) () (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "LenientBad") (EApp (EApp (EVar "unspeakable") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isFile") (EVar "LenientFile") (EIf (EBinOp "&&" (EFieldAccess (EVar "st") "isDir") (EApp (EVar "not") (EVar "linked"))) (EVar "LenientDir") (EVar "LenientSkip"))))))))
(DTypeSig false "lenientCollect" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "List") (TyCon "LenientEntry")))))))
(DFunDef false "lenientCollect" ((PVar "skip") (PVar "root") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "lenientKind") (EVar "full")) (arm (PCon "LenientSkip") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "LenientDir") () (EIf (EApp (EVar "skip") (EVar "full")) (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EVar "LenientDir")) (EApp (EVar "go") (EVar "rest"))))) (arm (PVar "kind") () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EVar "kind")) (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig false "lenientDir" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError"))))))))
(DFunDef false "lenientDir" ((PVar "skip") (PVar "root") (PVar "names")) (EApp (EApp (EVar "lenientSorted") (EVar "skip")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EApp (EApp (EApp (EVar "lenientCollect") (EVar "skip")) (EVar "root")) (EVar "names")))))
(DTypeSig false "lenientSorted" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "LenientEntry")) (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError")))))))
(DFunDef false "lenientSorted" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "lenientSorted" ((PVar "skip") (PCons (PTuple PWild (PVar "full") (PVar "kind")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "files") (PVar "notes")) (EApp (EApp (EVar "lenientSorted") (EVar "skip")) (EVar "rest"))) (DoExpr (EMatch (EVar "kind") (arm (PCon "LenientFile") () (ETuple (EBinOp "::" (EVar "full") (EVar "files")) (EVar "notes"))) (arm (PCon "LenientBad" (PVar "note")) () (ETuple (EVar "files") (EBinOp "::" (EVar "note") (EVar "notes")))) (arm (PCon "LenientSkip") () (ETuple (EVar "files") (EVar "notes"))) (arm (PCon "LenientDir") () (EMatch (EApp (EVar "Host.listDirRaw") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "files") (EBinOp "::" (EApp (EApp (EVar "fromHostTextAt") (EVar "full")) (EVar "e")) (EVar "notes")))) (arm (PCon "Ok" (PVar "subs")) () (EBlock (DoLet false false (PTuple (PVar "innerFiles") (PVar "innerNotes")) (EApp (EApp (EApp (EVar "lenientDir") (EVar "skip")) (EVar "full")) (EVar "subs"))) (DoExpr (ETuple (EBinOp "++" (EVar "innerFiles") (EVar "files")) (EBinOp "++" (EVar "innerNotes") (EVar "notes"))))))))))))
(DTypeSig true "walkTree" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "IoError")))))))
(DFunDef false "walkTree" ((PVar "keep") (PVar "root")) (EMatch (EApp (EVar "Host.listDirRaw") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (ETuple (EListLit) (EListLit (EApp (EApp (EVar "entryError") (EVar "root")) (EVar "e"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "treeDir") (EVar "keep")) (EVar "root")) (EVar "names")))))
(DTypeAlias false "TreeEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "FileKind"))))
(DTypeSig false "treeCollect" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "List") (TyCon "TreeEntry")))))))
(DFunDef false "treeCollect" ((PVar "keep") (PVar "root") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "root")) (EVar "name"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "keep") (EVar "full"))) (EApp (EVar "go") (EVar "rest")) (EMatch (EApp (EVar "entryKind") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EApp (EVar "Err") (EApp (EApp (EVar "unspeakable") (EVar "full")) (EVar "e")))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "Ok" (PCon "Directory")) () (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EApp (EVar "Ok") (EVar "Directory"))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "Ok" (PVar "kind")) () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EApp (EVar "Ok") (EVar "kind"))) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig false "treeDir" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "IoError"))))))))
(DFunDef false "treeDir" ((PVar "keep") (PVar "root") (PVar "names")) (EApp (EApp (EVar "treeSorted") (EVar "keep")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EApp (EApp (EApp (EVar "treeCollect") (EVar "keep")) (EVar "root")) (EVar "names")))))
(DTypeSig false "treeSorted" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "TreeEntry")) (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "IoError")))))))
(DFunDef false "treeSorted" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "treeSorted" ((PVar "keep") (PCons (PTuple PWild (PVar "full") (PVar "item")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "entries") (PVar "problems")) (EApp (EApp (EVar "treeSorted") (EVar "keep")) (EVar "rest"))) (DoExpr (EMatch (EVar "item") (arm (PCon "Err" (PVar "problem")) () (ETuple (EVar "entries") (EBinOp "::" (EVar "problem") (EVar "problems")))) (arm (PCon "Ok" (PCon "Directory")) () (EMatch (EApp (EVar "Host.listDirRaw") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "Directory")) (EVar "entries")) (EBinOp "::" (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")) (EVar "problems")))) (arm (PCon "Ok" (PVar "subs")) () (EBlock (DoLet false false (PTuple (PVar "innerEntries") (PVar "innerProblems")) (EApp (EApp (EApp (EVar "treeDir") (EVar "keep")) (EVar "full")) (EVar "subs"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "Directory")) (EBinOp "++" (EVar "innerEntries") (EVar "entries"))) (EBinOp "++" (EVar "innerProblems") (EVar "problems")))))))) (arm (PCon "Ok" (PVar "kind")) () (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "kind")) (EVar "entries")) (EVar "problems")))))))
(DTypeSig true "removeTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeTree" ((PVar "path")) (EMatch (EApp (EVar "treeRefusal") (EVar "path")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "InvalidInput")) (EBinOp "++" (EBinOp "++" (ELit (LString "removeTree: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (arm (PCon "None") () (EApp (EVar "removeEntry") (EVar "path")))))
(DTypeSig false "treeRefusal" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "treeRefusal" ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString "the path is empty"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is not an absolute path")))) (EIf (EApp (EVar "isEmpty") (EApp (EVar "segments") (EVar "path"))) (EApp (EVar "Some") (ELit (LString "refusing the root directory"))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "part")) (EBinOp "||" (EBinOp "==" (EVar "part") (ELit (LString "."))) (EBinOp "==" (EVar "part") (ELit (LString "..")))))) (EApp (EVar "segments") (EVar "path"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " has a . or .. component")))) (EVar "None"))))))
(DTypeSig false "removeEntry" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeEntry" ((PVar "path")) (EMatch (EApp (EVar "removeFound") (EVar "path")) (arm (PCon "Err" (PVar "e")) ((GBool (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "NotFound")))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "answer") () (EVar "answer"))))
(DTypeSig false "removeFound" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeFound" ((PVar "path")) (EMatch (EApp (EVar "isSymlink") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOENT"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "path")) (EVar "e"))))) (arm (PCon "Ok" (PCon "True")) () (EApp (EVar "removeFile") (EVar "path"))) (arm (PCon "Ok" (PCon "False")) () (EMatch (EApp (EVar "stat") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "NotFound")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EApp (EVar "removeDirTree") (EVar "path")) (EApp (EVar "removeFile") (EVar "path"))))))))
(DTypeSig false "removeDirTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeDirTree" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "grantOwner") (EVar "path"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listDir") (EVar "path"))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "removeEntries") (EVar "path")) (EVar "names"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "leftBehind") (EVar "path")) (EVar "names"))) (EApp (EVar "Host.removeDirRaw") (EVar "path"))))))))))))))
(DTypeSig false "leftBehind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "leftBehind" ((PVar "path") (PVar "names") (PVar "e")) (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "contains") (ELit (LString "�")))) (EVar "names")) (arm (PCons (PVar "name") PWild) () (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOTEMPTY"))) (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST")))) (EApp (EApp (EApp (EVar "newAt") (EApp (EApp (EVar "join") (EVar "path")) (EVar "name"))) (EVar "InvalidData")) (ELit (LString "the name of this entry is not UTF-8, so no path names it and it is left in place"))) (EApp (EApp (EVar "fromHostTextAt") (EVar "path")) (EVar "e")))) (arm (PList) () (EApp (EApp (EVar "fromHostTextAt") (EVar "path")) (EVar "e")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "removeEntries" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeEntry") (EApp (EApp (EVar "join") (EVar "dir")) (EVar "name")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))))
(DTypeSig false "grantOwner" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "grantOwner" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileMode") (EVar "path"))) (ELam ((PVar "mode")) (EIf (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 448))) (ELit (LInt 448))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "setFileMode") (EVar "path")) (EApp (EApp (EVar "bitOr") (EVar "mode")) (ELit (LInt 448))))))))
(DTypeSig true "withTempDir" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a"))))))
(DFunDef false "withTempDir" ((PVar "prefix") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "makeTempDir") (EVar "prefix")))) (ELam ((PVar "dir")) (ELet false (PVar "value") (EApp (EVar "body") (EVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeTree") (EVar "dir"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EVar "value"))))))))))
(DTypeSig true "glob" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "glob" ((PVar "pattern")) (EBlock (DoLet false false (PVar "dirs") (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "pattern"))) (DoExpr (EMatch (EApp (EVar "wildcardIndex") (EVar "pattern")) (arm (PCon "None") () (EMatch (EApp (EVar "stat") (EVar "pattern")) (arm (PCon "Ok" (PVar "st")) () (EApp (EVar "Ok") (EIf (EIf (EVar "dirs") (EFieldAccess (EVar "st") "isDir") (EFieldAccess (EVar "st") "isFile")) (EListLit (EVar "pattern")) (EListLit)))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EListLit))))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "prefix") (EApp (EVar "dirPrefix") (EApp (EApp (EVar "take") (EVar "i")) (EVar "pattern")))) (DoLet false false (PVar "prefixDir") (EIf (EBinOp "==" (EVar "prefix") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "/"))))) (DoLet false false (PVar "own") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "dirs") (EBinOp "/=" (EVar "prefix") (ELit (LString "")))) (EApp (EApp (EVar "matchGlob") (EVar "pattern")) (EVar "prefixDir"))) (EListLit (EVar "prefixDir")) (EListLit))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "paths")) (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filter") (EApp (EVar "matchGlob") (EVar "pattern"))) (EApp (EApp (EVar "map") (EApp (EVar "dropDotSlash") (EVar "prefix"))) (EVar "paths")))))) (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EIf (EVar "dirs") (EVar "FilesAndDirs") (EVar "FilesOnly"))) (EApp (EApp (EVar "globLevels") (EVar "prefix")) (EVar "pattern"))) (EApp (EApp (EApp (EVar "globSkip") (EVar "dirs")) (EVar "prefix")) (EVar "pattern"))) (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (ELit (LString ".")) (EVar "prefix")))))))))))
(DTypeSig false "globLevels" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "globLevels" ((PVar "prefix") (PVar "pattern")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "**"))))) (EApp (EVar "segments") (EVar "pattern"))) (EUnOp "-" (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "length") (EApp (EVar "segments") (EVar "pattern"))) (EApp (EVar "length") (EApp (EVar "segments") (EVar "prefix"))))))
(DTypeSig false "globSkip" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "globSkip" ((PVar "dirs") (PVar "prefix") (PVar "pattern") (PVar "full")) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "dropDotSlash") (EVar "prefix")) (EVar "full"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDotName") (EApp (EVar "segments") (EVar "rel"))) (EApp (EVar "not") (EApp (EApp (EVar "globReaches") (EVar "pattern")) (EVar "rel")))) (EApp (EVar "not") (EBinOp "&&" (EVar "dirs") (EApp (EApp (EVar "matchGlob") (EVar "pattern")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString "/"))))))))))
(DTypeSig false "globReaches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "globReaches" ((PVar "pattern") (PVar "dir")) (EApp (EApp (EVar "reachSegments") (EApp (EVar "segments") (EVar "pattern"))) (EApp (EVar "segments") (EVar "dir"))))
(DTypeSig false "reachSegments" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "reachSegments" ((PList) (PList)) (EVar "False"))
(DFunDef false "reachSegments" ((PCons PWild PWild) (PList)) (EVar "True"))
(DFunDef false "reachSegments" ((PList) (PCons PWild PWild)) (EVar "False"))
(DFunDef false "reachSegments" ((PCons (PLit (LString "**")) (PVar "ps")) (PCons (PVar "d") (PVar "ds"))) (EBinOp "||" (EApp (EApp (EVar "reachSegments") (EVar "ps")) (EBinOp "::" (EVar "d") (EVar "ds"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "d"))) (EApp (EApp (EVar "reachSegments") (EBinOp "::" (ELit (LString "**")) (EVar "ps"))) (EVar "ds")))))
(DFunDef false "reachSegments" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "d") (PVar "ds"))) (EBinOp "&&" (EApp (EApp (EVar "matchGlob") (EVar "p")) (EVar "d")) (EApp (EApp (EVar "reachSegments") (EVar "ps")) (EVar "ds"))))
(DTypeSig false "isDotName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isDotName" ((PVar "segs")) (EMatch (EApp (EVar "last") (EVar "segs")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")))))
(DTypeSig false "wildcardIndex" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "wildcardIndex" ((PVar "s")) (EMatch (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "*"))) (EVar "s")) (EApp (EApp (EVar "indexOf") (ELit (LString "?"))) (EVar "s"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EVar "Some") (EApp (EApp (EVar "min") (EVar "a")) (EVar "b")))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "None")) () (EApp (EVar "Some") (EVar "a"))) (arm (PTuple (PCon "None") (PVar "b")) () (EVar "b"))))
(DTypeSig false "dirPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirPrefix" ((PVar "head")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "/"))) (EVar "head")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PLit (LInt 0))) () (ELit (LString "/"))) (arm (PCon "Some" (PVar "j")) () (EApp (EApp (EVar "take") (EVar "j")) (EVar "head")))))
(DTypeSig false "dropDotSlash" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropDotSlash" ((PVar "prefix") (PVar "p")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "p"))) (EApp (EApp (EVar "drop") (ELit (LInt 2))) (EVar "p")) (EVar "p")))
(DTypeSig false "filesOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "filesOnly" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "filesOnly" ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "isFile") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "p") (EVar "$sec$s")))) (EApp (EVar "filesOnly") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "filesOnly") (EVar "rest")))))
(DTypeSig true "fixtureFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureFiles" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "walkDir") (EVar "root")))) (ELam ((PVar "paths")) (EApp (EApp (EVar "nonEmptyFiles") (EVar "root")) (EVar "paths")))))
(DTypeSig false "nonEmptyFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nonEmptyFiles" ((PVar "root") (PVar "paths")) (EMatch (EApp (EVar "filesOnly") (EVar "paths")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "toHostText") (EVar "e")))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture files found"))))) (arm (PCon "Ok" (PVar "fs")) () (EApp (EVar "Ok") (EVar "fs")))))
(DTypeSig true "fixtureFilesIn" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureFilesIn" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "names")) (EApp (EApp (EVar "nonEmptyFiles") (EVar "root")) (EApp (EVar "sort") (EApp (EApp (EVar "map") (EApp (EVar "join") (EVar "root"))) (EVar "names")))))))
(DTypeSig false "dirsOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dirsOnly" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "dirsOnly" ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "isDir") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "p") (EVar "$sec$s")))) (EApp (EVar "dirsOnly") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "dirsOnly") (EVar "rest")))))
(DTypeSig true "fixtureDirs" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureDirs" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "names")) (EMatch (EApp (EVar "dirsOnly") (EApp (EApp (EVar "map") (EApp (EVar "join") (EVar "root"))) (EVar "names"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "toHostText") (EVar "e")))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture directories found"))))) (arm (PCon "Ok" (PVar "ds")) () (EApp (EVar "Ok") (EVar "ds")))))))
(DTypeSig true "expectUnitCount" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "expectUnitCount" ((PVar "want") (PVar "units")) (EBlock (DoLet false false (PVar "got") (EApp (EVar "length") (EVar "units"))) (DoExpr (EIf (EBinOp "==" (EVar "got") (EVar "want")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "want")))) (ELit (LString " units, found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "got")))) (ELit (LString ""))))))))
(DProp false "Eq FileStat is reflexive and field-discriminating" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "base") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "base") (EVar "base")) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "size" (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "isDir" (EApp (EVar "not") (EVar "b")))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "isFile" (EVar "b"))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "mtime" (EBinOp "+" (EApp (EVar "intToFloat") (EVar "n")) (ELit (LFloat 1.0))))))) (EVar "False"))))))
(DProp false "Debug FileStat separates records that Eq separates" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "x") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n")))))) (DoLet false false (PVar "y") (EVariantUpdate "FileStat" (EVar "x") ((fa "size" (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "debug") (EVar "x")) (EApp (EVar "debug") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n"))))))) (EBinOp "==" (EBinOp "==" (EApp (EVar "debug") (EVar "x")) (EApp (EVar "debug") (EVar "y"))) (EVar "False"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "toArray" false))))
(DUse false (UseGroup ("core") ((mem "Result" true))))
(DUse false (UseGroup ("file_mode") ((mem "ownerOnlyMode" false))))
(DUse false (UseAlias ("fs_host") "Host"))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "fromHostText" false) (mem "fromHostTextAt" false) (mem "new" false) (mem "newAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "dirname" false) (mem "join" false) (mem "matchGlob" false) (mem "segments" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "drop" false) (mem "endsWith" false) (mem "indexOf" false) (mem "lastIndexOf" false) (mem "split" false) (mem "splitLines" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "take" false))))
(DTypeSig true "readFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "readFile" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.readFileRaw") (EVar "path"))))
(DTypeSig true "readFileBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bytes")))))
(DFunDef false "readFileBytes" ((PVar "path")) (EApp (EApp (EMethodRef "map") (EVar "fromArrayAssumeByteDomain")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.readFileBytesRaw") (EVar "path")))))
(DTypeSig true "readLines" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "readLines" ((PVar "path")) (EApp (EApp (EMethodRef "map") (EVar "splitLines")) (EApp (EVar "readFile") (EVar "path"))))
(DUse true (UseGroup ("file_mode") ((mem "writeFilePrivate" false))))
(DTypeSig true "writeFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "writeFile" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.writeFileRaw") (EVar "path")) (EVar "text"))))
(DTypeSig true "writeFileBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Bytes") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "writeFileBytes" ((PVar "path") (PVar "content")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.writeFileBytesRaw") (EVar "path")) (EApp (EVar "toArray") (EVar "content")))))
(DTypeSig true "appendFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "appendFile" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.appendFileRaw") (EVar "path")) (EVar "text"))))
(DTypeSig true "listDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "listDir" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.listDirRaw") (EVar "path"))))
(DTypeSig true "makeDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "makeDir" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.makeDirRaw") (EVar "path"))))
(DTypeSig true "removeFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeFile" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.removeFileRaw") (EVar "path"))))
(DTypeSig true "removeDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeDir" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.removeDirRaw") (EVar "path"))))
(DTypeSig true "rename" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "rename" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "moveError") (EVar "src")) (EVar "dst"))) (EApp (EApp (EVar "Host.renameRaw") (EVar "src")) (EVar "dst"))))
(DTypeSig true "renameLink" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "renameLink" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "moveError") (EVar "src")) (EVar "dst"))) (EApp (EApp (EVar "Host.renameLinkRaw") (EVar "src")) (EVar "dst"))))
(DTypeSig false "moveError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "moveError" ((PVar "src") (PVar "dst") (PVar "e")) (EIf (EApp (EApp (EVar "refuses") (EVar "dst")) (EFieldAccess (EApp (EVar "fromHostText") (EVar "e")) "message")) (EApp (EApp (EVar "fromHostTextAt") (EVar "dst")) (EVar "e")) (EApp (EApp (EVar "fromHostTextAt") (EVar "src")) (EVar "e"))))
(DTypeSig false "refuses" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "refuses" ((PVar "path") (PVar "message")) (EApp (EApp (EDictApp "any") (ELam ((PVar "said")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString "")))) (EVar "message")))) (EListLit (ELit (LString "is outside the granted authority")) (ELit (LString "cannot be resolved to a real path")) (ELit (LString "resolves through a name that is not UTF-8")))))
(DTypeSig true "canonicalizePath" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "canonicalizePath" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.canonicalizePathRaw") (EVar "path"))))
(DTypeSig true "readLink" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "readLink" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.readLinkRaw") (EVar "path"))))
(DTypeSig true "createSymlink" (TyFun (TyNamed "target" (TyCon "String")) (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "createSymlink" ((PVar "target") (PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.createSymlinkRaw") (EVar "target")) (EVar "path"))))
(DTypeSig true "fileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))
(DFunDef false "fileMode" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.fileModeRaw") (EVar "path"))))
(DTypeSig true "setFileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "setFileMode" ((PVar "path") (PVar "mode")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.setFileModeRaw") (EVar "path")) (EVar "mode"))))
(DTypeSig true "setModifiedTime" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Float") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "setModifiedTime" ((PVar "path") (PVar "seconds")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "Host.setModifiedTimeRaw") (EVar "path")) (EVar "seconds"))))
(DTypeSig true "fsync" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "fsync" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "Host.fsyncRaw") (EVar "path"))))
(DData Public "FileStat" () ((variant "FileStat" (ConNamed (field "size" (TyCon "Int")) (field "isDir" (TyCon "Bool")) (field "isFile" (TyCon "Bool")) (field "mtime" (TyCon "Float"))))) ())
(DImpl true "Eq" ((TyCon "FileStat")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FileStat" ((rf "size" (PVar "$der$a0")) (rf "isDir" (PVar "$der$a1")) (rf "isFile" (PVar "$der$a2")) (rf "mtime" (PVar "$der$a3"))) false) (PRec "FileStat" ((rf "size" (PVar "$der$b0")) (rf "isDir" (PVar "$der$b1")) (rf "isFile" (PVar "$der$b2")) (rf "mtime" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "FileStat")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FileStat" ((rf "size" (PVar "$der$a0")) (rf "isDir" (PVar "$der$a1")) (rf "isFile" (PVar "$der$a2")) (rf "mtime" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FileStat {")) (ELit (LString " size = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", isDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", isFile = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mtime = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "stat" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "FileStat")))))
(DFunDef false "stat" ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "sz") (PVar "d") (PVar "f") (PVar "m"))) (ERecordCreate "FileStat" ((fa "size" (EVar "sz")) (fa "isDir" (EVar "d")) (fa "isFile" (EVar "f")) (fa "mtime" (EVar "m")))))) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "p"))) (EApp (EVar "statFile") (EVar "p")))))
(DTypeSig true "isDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bool")))))
(DFunDef false "isDir" ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "isDir"))) (EApp (EVar "stat") (EVar "p"))))
(DTypeSig true "isFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bool")))))
(DFunDef false "isFile" ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "isFile"))) (EApp (EVar "stat") (EVar "p"))))
(DTypeSig true "fileSize" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Int")))))
(DFunDef false "fileSize" ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "size"))) (EApp (EVar "stat") (EVar "p"))))
(DData Public "FileKind" () ((variant "RegularFile" (ConPos)) (variant "Directory" (ConPos)) (variant "SymbolicLink" (ConPos)) (variant "SpecialFile" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FileKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegularFile") (PCon "RegularFile")) () (EVar "True")) (arm (PTuple (PCon "Directory") (PCon "Directory")) () (EVar "True")) (arm (PTuple (PCon "SymbolicLink") (PCon "SymbolicLink")) () (EVar "True")) (arm (PTuple (PCon "SpecialFile") (PCon "SpecialFile")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FileKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RegularFile") () (ELit (LString "RegularFile"))) (arm (PCon "Directory") () (ELit (LString "Directory"))) (arm (PCon "SymbolicLink") () (ELit (LString "SymbolicLink"))) (arm (PCon "SpecialFile") () (ELit (LString "SpecialFile")))))))
(DTypeSig true "entryKind" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "FileKind")))))
(DFunDef false "entryKind" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "isSymlink") (EVar "path")))) (ELam ((PVar "link")) (EIf (EVar "link") (EApp (EVar "Ok") (EVar "SymbolicLink")) (EApp (EApp (EMethodRef "map") (EVar "kindOfStat")) (EApp (EVar "stat") (EVar "path")))))))
(DTypeSig false "kindOfStat" (TyFun (TyCon "FileStat") (TyCon "FileKind")))
(DFunDef false "kindOfStat" ((PVar "st")) (EIf (EFieldAccess (EVar "st") "isDir") (EVar "Directory") (EIf (EFieldAccess (EVar "st") "isFile") (EVar "RegularFile") (EIf (EVar "otherwise") (EVar "SpecialFile") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "findProgram" (TyFun (TyCon "String") (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProgram" ((PVar "name")) (EIf (EBinOp "==" (EVar "name") (ELit (LString ""))) (EVar "None") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "name")) (EIf (EApp (EVar "isProgramFile") (EVar "name")) (EApp (EVar "Some") (EVar "name")) (EVar "None")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "name")) (EApp (EApp (EVar "programIn") (ELit (LString "."))) (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "getEnv") (ELit (LString "PATH")))) (ELam ((PVar "searchPath")) (EApp (EApp (EVar "firstProgram") (EVar "name")) (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "searchPath")))))))))
(DTypeSig false "isProgramFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Bool"))))
(DFunDef false "isProgramFile" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "True") PWild)) () (EMatch (EApp (EVar "Host.fileModeRaw") (EVar "path")) (arm (PCon "Ok" (PVar "mode")) () (EBinOp "/=" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 73))) (ELit (LInt 0)))) (arm (PCon "Err" PWild) () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "firstProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstProgram" (PWild (PList)) (EVar "None"))
(DFunDef false "firstProgram" ((PVar "name") (PCons (PVar "dir") (PVar "rest"))) (EMatch (EApp (EApp (EVar "programIn") (EVar "dir")) (EVar "name")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EVar "firstProgram") (EVar "name")) (EVar "rest")))))
(DTypeSig false "programIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "programIn" ((PVar "dir") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "absoluteDir") (EVar "dir"))) (ELam ((PVar "base")) (ELet false (PVar "candidate") (EApp (EApp (EVar "join") (EVar "base")) (EVar "name")) (EIf (EApp (EVar "isProgramFile") (EVar "candidate")) (EApp (EVar "Some") (EVar "candidate")) (EVar "None"))))))
(DTypeSig false "absoluteDir" (TyFun (TyCon "String") (TyEffect ("Env") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "absoluteDir" ((PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EApp (EVar "Some") (EVar "dir")) (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "here")) () (EApp (EVar "Some") (EIf (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EVar "here") (EApp (EApp (EVar "join") (EVar "here")) (EVar "dir"))))))))
(DTypeSig true "createNew" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Bool")))))
(DFunDef false "createNew" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "False"))))
(DTypeSig true "copyFile" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileRead" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "copyFile" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "copyError") (EVar "src")) (EVar "dst"))) (EApp (EApp (EVar "copyFileRaw") (EVar "src")) (EVar "dst"))))
(DTypeSig false "copyError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "copyError" ((PVar "src") (PVar "dst") (PVar "e")) (EBlock (DoLet false false (PVar "read") (EApp (EVar "fromHostText") (EVar "e"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "src"))) (ELit (LString ": ")))) (EFieldAccess (EVar "read") "message")) (EApp (EApp (EVar "refuses") (EVar "src")) (EFieldAccess (EVar "read") "message"))) (EApp (EApp (EVar "fromHostTextAt") (EVar "src")) (EVar "e")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": ")))) (EFieldAccess (EVar "read") "message")) (EApp (EApp (EVar "refuses") (EVar "dst")) (EFieldAccess (EVar "read") "message"))) (EApp (EApp (EVar "fromHostTextAt") (EVar "dst")) (EVar "e")) (EVar "read"))))))
(DTypeSig true "editFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))) (TyEffect ((atom "FileRead" (name "path")) (atom "FileWrite" (name "path"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "editFile" ((PVar "path") (PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "newAt") (EVar "path")) (EVar "InvalidData"))) (EApp (EVar "f") (EVar "text")))) (ELam ((PVar "edited")) (EIf (EBinOp "==" (EVar "edited") (EVar "text")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "edited"))))))))
(DTypeSig true "editFiles" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "editFiles" ((PVar "edits")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planEdits") (EVar "edits")) (EListLit))) (ELam ((PVar "planned")) (EApp (EVar "writeChanged") (EVar "planned")))))
(DData Private "Planned" () ((variant "Planned" (ConNamed (field "file" (TyCon "String")) (field "path" (TyCon "String")) (field "before" (TyCon "String")) (field "after" (TyCon "String"))))) ())
(DTypeSig false "planEdits" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "Planned")) (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "Planned")))))))
(DFunDef false "planEdits" ((PList) (PVar "done")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "done"))))
(DFunDef false "planEdits" ((PCons (PTuple (PVar "path") (PVar "f")) (PVar "rest")) (PVar "done")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "canonicalizePath") (EVar "path"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "plannedFor") (EVar "file")) (EVar "path")) (EVar "done"))) (ELam ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "newAt") (EVar "path")) (EVar "InvalidData"))) (EApp (EVar "f") (EFieldAccess (EVar "entry") "after")))) (ELam ((PVar "after")) (EApp (EApp (EVar "planEdits") (EVar "rest")) (EApp (EApp (EVar "replacePlanned") (ERecordUpdate (EVar "entry") ((fa "after" (EVar "after"))))) (EVar "done"))))))))))
(DTypeSig false "plannedFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Planned")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Planned")))))))
(DFunDef false "plannedFor" ((PVar "file") (PVar "path") (PVar "done")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "file") (EVar "file")))) (EVar "done")) (arm (PCon "Some" (PVar "entry")) () (EApp (EVar "Ok") (EVar "entry"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ERecordCreate "Planned" ((fa "file" (EVar "file")) (fa "path" (EVar "path")) (fa "before" (EVar "text")) (fa "after" (EVar "text")))))) (EApp (EVar "readFile") (EVar "path"))))))
(DTypeSig false "replacePlanned" (TyFun (TyCon "Planned") (TyFun (TyApp (TyCon "List") (TyCon "Planned")) (TyApp (TyCon "List") (TyCon "Planned")))))
(DFunDef false "replacePlanned" ((PVar "entry") (PVar "done")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "file") (EFieldAccess (EVar "entry") "file")))) (EVar "done")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EIf (EBinOp "==" (EFieldAccess (EVar "p") "file") (EFieldAccess (EVar "entry") "file")) (EVar "entry") (EVar "p")))) (EVar "done")) (EBinOp "::" (EVar "entry") (EVar "done"))))
(DTypeSig false "writeChanged" (TyFun (TyApp (TyCon "List") (TyCon "Planned")) (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "writeChanged" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeChanged" ((PCons (PVar "entry") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EFieldAccess (EVar "entry") "after") (EFieldAccess (EVar "entry") "before")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "entry") "path")) (EFieldAccess (EVar "entry") "after")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "writeChanged") (EVar "rest")))))))
(DTypeSig true "copyTree" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "copyTree" ((PVar "src") (PVar "dst")) (EIf (EBinOp "||" (EBinOp "==" (EVar "src") (ELit (LString ""))) (EBinOp "==" (EVar "dst") (ELit (LString "")))) (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "NotFound")) (ELit (LString "copyTree: empty path")))) (EIf (EBinOp "||" (EApp (EVar "fileExists") (EVar "dst")) (EApp (EVar "listedInParent") (EVar "dst"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "dst")) (EVar "AlreadyExists")) (ELit (LString "already exists")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stat") (EVar "src"))) (ELam ((PVar "st")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "st") "isDir")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "src")) (EVar "NotADirectory")) (ELit (LString "not a directory")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EVar "FilesAndDirs")) (EUnOp "-" (ELit (LInt 1)))) (ELam (PWild) (EVar "False"))) (EVar "src"))) (ELam ((PVar "dirs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "walkFiles") (EVar "src"))) (ELam ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "makeDirAll") (EVar "dst"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "copyEntries") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "src")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "src"))))) (ELit (LString "/")))) (EVar "dst")) (EBinOp "++" (EVar "dirs") (EVar "files")))))))))))))))))
(DTypeSig false "listedInParent" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Bool"))))
(DFunDef false "listedInParent" ((PVar "path")) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "withoutTrailingSlashes") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "Host.listDirRaw") (EApp (EVar "dirname") (EVar "bare"))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EDictApp "elem") (EApp (EVar "basename") (EVar "bare"))) (EVar "names"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DTypeSig false "withoutTrailingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutTrailingSlashes" ((PVar "path")) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "shorter")) () (EApp (EVar "withoutTrailingSlashes") (EVar "shorter"))) (arm (PCon "None") () (EVar "path"))))
(DTypeSig false "copyEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "copyEntries" ((PVar "prefix") (PVar "dst") (PVar "entries0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "entry") (PVar "rest"))) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "optionOr") (EVar "entry")) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "entry")))) (DoExpr (EMatch (EApp (EApp (EVar "copyEntry") (EVar "entry")) (EApp (EApp (EVar "join") (EVar "dst")) (EVar "rel"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "entries0"))))
(DTypeSig false "copyEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "copyEntry" ((PVar "from") (PVar "to")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "from")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (EVar "to")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "to")))) (DoExpr (EApp (EVar "makeDir") (EVar "dir")))) (EApp (EApp (EVar "copyFile") (EVar "from")) (EVar "to"))))
(DTypeSig true "errCode" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "errCode" ((PVar "e")) (EBlock (DoLet false false (PVar "read") (EApp (EVar "fromHostText") (EVar "e"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "read") "message") (EVar "e")) (ELit (LString "")) (EFieldAccess (EVar "read") "code")))))
(DTypeSig false "entryError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "entryError" ((PVar "full") (PVar "e")) (EApp (EApp (EVar "unspeakable") (EVar "full")) (EApp (EApp (EVar "fromHostTextAt") (EVar "full")) (EVar "e"))))
(DTypeSig false "unspeakable" (TyFun (TyCon "String") (TyFun (TyCon "IoError") (TyCon "IoError"))))
(DFunDef false "unspeakable" ((PVar "full") (PVar "e")) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "�"))) (EVar "full")) (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "NotFound"))) (EApp (EApp (EApp (EVar "newAt") (EVar "full")) (EVar "InvalidData")) (ELit (LString "the name of this entry is not UTF-8, so no path names it"))) (EVar "e")))
(DTypeSig true "replaceDurably" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "replaceDurably" ((PVar "staged") (PVar "target") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "staged"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EApp (EVar "keptMode") (EVar "target"))) (EVar "content")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "commitStaged") (EVar "staged")) (EVar "target")))))))
(DTypeSig true "replaceDurablyBytes" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bytes") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))
(DFunDef false "replaceDurablyBytes" ((PVar "staged") (PVar "target") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "staged"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EApp (EVar "keptMode") (EVar "target"))) (ELit (LString ""))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "staged"))) (EApp (EApp (EVar "Host.writeFileBytesRaw") (EVar "staged")) (EApp (EVar "toArray") (EVar "content"))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "commitStaged") (EVar "staged")) (EVar "target")))))))))))
(DTypeSig false "commitStaged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "commitStaged" ((PVar "staged") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fsync") (EVar "staged"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "renameError") (EVar "staged")) (EVar "target"))) (EApp (EApp (EVar "Host.renameRaw") (EVar "staged")) (EVar "target")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (ELet false (PVar "dir") (EApp (EVar "dirname") (EVar "target")) (EApp (EVar "fsync") (EVar "dir"))))))))))))
(DTypeSig false "renameError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "renameError" ((PVar "staged") (PVar "target") (PVar "e")) (EApp (EApp (EVar "about") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "staged"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EVar "e")))
(DTypeSig false "about" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "about" ((PVar "subject") (PVar "e")) (EBlock (DoLet false false (PVar "read") (EApp (EVar "fromHostText") (EVar "e"))) (DoExpr (ERecordUpdate (EVar "read") ((fa "subject" (EApp (EVar "Some") (EVar "subject"))) (fa "message" (EApp (EVar "textAfterLastColon") (EFieldAccess (EVar "read") "message"))))))))
(DTypeSig false "textAfterLastColon" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "textAfterLastColon" ((PVar "rest")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString ": "))) (EVar "rest")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "rest"))) (arm (PCon "None") () (EVar "rest"))))
(DTypeSig false "keptMode" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Int"))))
(DFunDef false "keptMode" ((PVar "target")) (EMatch (EApp (EVar "Host.fileModeRaw") (EVar "target")) (arm (PCon "Ok" (PVar "mode")) () (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 511)))) (arm (PCon "Err" PWild) () (EVar "ownerOnlyMode"))))
(DTypeSig true "makeDirAll" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "makeDirAll" ((PVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "about") (EVar "path"))) (EApp (EVar "makeDirs") (EVar "path"))))
(DTypeSig false "makeDirs" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "makeDirs" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EBinOp "==" (EVar "path") (ELit (LString ".")))) (EBinOp "==" (EVar "path") (ELit (LString "/")))) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "Host.makeDirRaw") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "errCode") (EVar "e")) (arm (PLit (LString "EEXIST")) () (EApp (EApp (EVar "existingDir") (EVar "path")) (EVar "e"))) (arm (PLit (LString "ENOENT")) () (EMatch (EApp (EVar "makeDirs") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "Host.makeDirRaw") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e2")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e2")) (ELit (LString "EEXIST"))) (EApp (EApp (EVar "existingDir") (EVar "path")) (EVar "e2")) (EApp (EVar "Err") (EVar "e2")))))) (arm (PCon "Err" (PVar "pe")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "pe")) (ELit (LString "EEXIST"))) (EApp (EVar "Err") (EVar "e")) (EApp (EVar "Err") (EVar "pe")))))) (arm PWild () (EApp (EVar "Err") (EVar "e"))))))))
(DTypeSig false "existingDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "existingDir" ((PVar "path") (PVar "e")) (EMatch (EApp (EVar "isDir") (EVar "path")) (arm (PCon "Ok" (PCon "True")) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig true "makeDirAllDurably" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "makeDirAllDurably" ((PVar "path")) (EMatch (EApp (EVar "durableWalk") (EVar "path")) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PCon "Unmade" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Err" (PCon "Unflushed" (PVar "e"))) () (EApp (EVar "Err") (EVar "e")))))
(DData Private "DurableErr" () ((variant "Unmade" (ConPos (TyCon "IoError"))) (variant "Unflushed" (ConPos (TyCon "IoError")))) ())
(DTypeSig false "durableWalk" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "DurableErr")) (TyCon "Unit")))))
(DFunDef false "durableWalk" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EBinOp "==" (EVar "path") (ELit (LString ".")))) (EBinOp "==" (EVar "path") (ELit (LString "/")))) (EBinOp "==" (EApp (EVar "isDir") (EVar "path")) (EApp (EVar "Ok") (EVar "True")))) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "durableWalk") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "makeDirAll") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "Host.fsyncRaw") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unflushed") (EApp (EApp (EVar "fromHostTextAt") (EApp (EVar "dirname") (EVar "path"))) (EVar "e"))))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (ELit LUnit))))))) (arm (PCon "Err" (PCon "Unflushed" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "Unflushed") (EVar "e")))) (arm (PCon "Err" (PCon "Unmade" (PVar "pe"))) () (EMatch (EApp (EVar "makeDirAll") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "pe")))))))))
(DTypeSig true "walkDir" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkDir" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listDir") (EVar "root"))) (ELam ((PVar "entries")) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "entries")))))
(DTypeSig false "walkEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkEntries" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "walkEntries" ((PVar "root") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EMatch (EApp (EVar "Host.listDirRaw") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "subs")) () (EMatch (EApp (EApp (EVar "walkEntries") (EVar "full")) (EVar "subs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "inner")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "after")) (EBinOp "::" (EVar "full") (EBinOp "++" (EVar "inner") (EVar "after"))))) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "rest"))))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "rest")))))))))
(DTypeSig true "walkFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkFiles" ((PVar "root")) (EApp (EApp (EVar "walkFilesSkipping") (ELam (PWild) (EVar "False"))) (EVar "root")))
(DTypeSig true "walkFilesSkipping" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkFilesSkipping" ((PVar "skip") (PVar "root")) (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EVar "FilesOnly")) (EUnOp "-" (ELit (LInt 1)))) (EVar "skip")) (EVar "root")))
(DData Private "WalkKind" () ((variant "FilesOnly" (ConPos)) (variant "FilesAndDirs" (ConPos))) ())
(DTypeSig false "listsDirs" (TyFun (TyCon "WalkKind") (TyCon "Bool")))
(DFunDef false "listsDirs" ((PCon "FilesOnly")) (EVar "False"))
(DFunDef false "listsDirs" ((PCon "FilesAndDirs")) (EVar "True"))
(DTypeSig false "walkFilesTo" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "walkFilesTo" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root")) (EMatch (EApp (EVar "Host.listDirRaw") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "root")) (EVar "e")))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EApp (EApp (EVar "walkDirSorted") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EVar "root")) (EVar "names")))))
(DTypeAlias false "WalkEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyCon "Bool")))
(DTypeSig false "collectEntries" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "WalkEntry"))))))))))
(DFunDef false "collectEntries" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root") (PVar "names0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "unspeakable") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EIf (EBinOp "||" (EApp (EVar "skip") (EVar "full")) (EBinOp "&&" (EBinOp "==" (EVar "levels") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EVar "listsDirs") (EVar "kind"))))) (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EVar "True")) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))) (EIf (EFieldAccess (EVar "st") "isFile") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EVar "False")) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "names0"))))
(DTypeSig false "walkDirSorted" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "walkDirSorted" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root") (PVar "names")) (EBlock (DoLet false false (PVar "collected") (EApp (EApp (EApp (EApp (EApp (EVar "collectEntries") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EVar "root")) (EVar "names"))) (DoExpr (EMatch (EVar "collected") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EVar "walkSorted") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EVar "entries"))))))))
(DTypeSig false "walkSorted" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "WalkEntry")) (TyEffect ("FileRead") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "walkSorted" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PTuple PWild (PVar "full") (PVar "isDirectory")) (PVar "rest"))) (EIf (EVar "isDirectory") (EIf (EBinOp "&&" (EApp (EVar "listsDirs") (EVar "kind")) (EBinOp "==" (EVar "levels") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString "/"))) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest"))) (EMatch (EApp (EVar "Host.listDirRaw") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "subs")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "walkDirSorted") (EVar "kind")) (EApp (EVar "belowLevel") (EVar "levels"))) (EVar "skip")) (EVar "full")) (EVar "subs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "inner")) () (EBlock (DoLet false false (PVar "here") (EIf (EApp (EVar "listsDirs") (EVar "kind")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString "/"))) (EVar "inner")) (EVar "inner"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "here") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))))) (EIf (EApp (EVar "listsDirs") (EVar "kind")) (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "belowLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "belowLevel" ((PVar "levels")) (EIf (EBinOp "<" (EVar "levels") (ELit (LInt 0))) (EVar "levels") (EBinOp "-" (EVar "levels") (ELit (LInt 1)))))
(DTypeSig true "walkFilesLenient" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError"))))))
(DFunDef false "walkFilesLenient" ((PVar "root")) (EApp (EApp (EVar "walkFilesLenientSkipping") (ELam (PWild) (EVar "False"))) (EVar "root")))
(DTypeSig true "walkFilesLenientSkipping" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError")))))))
(DFunDef false "walkFilesLenientSkipping" ((PVar "skip") (PVar "root")) (EMatch (EApp (EVar "Host.listDirRaw") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (ETuple (EListLit) (EListLit (EApp (EApp (EVar "fromHostTextAt") (EVar "root")) (EVar "e"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "lenientDir") (EVar "skip")) (EVar "root")) (EVar "names")))))
(DData Private "LenientKind" () ((variant "LenientFile" (ConPos)) (variant "LenientDir" (ConPos)) (variant "LenientBad" (ConPos (TyCon "IoError"))) (variant "LenientSkip" (ConPos))) ())
(DTypeAlias false "LenientEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyCon "LenientKind")))
(DTypeSig false "lenientKind" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "LenientKind"))))
(DFunDef false "lenientKind" ((PVar "full")) (EMatch (EApp (EVar "isSymlink") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "LenientBad") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "linked")) () (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "LenientBad") (EApp (EApp (EVar "unspeakable") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isFile") (EVar "LenientFile") (EIf (EBinOp "&&" (EFieldAccess (EVar "st") "isDir") (EApp (EVar "not") (EVar "linked"))) (EVar "LenientDir") (EVar "LenientSkip"))))))))
(DTypeSig false "lenientCollect" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "List") (TyCon "LenientEntry")))))))
(DFunDef false "lenientCollect" ((PVar "skip") (PVar "root") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "lenientKind") (EVar "full")) (arm (PCon "LenientSkip") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "LenientDir") () (EIf (EApp (EVar "skip") (EVar "full")) (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EVar "LenientDir")) (EApp (EVar "go") (EVar "rest"))))) (arm (PVar "kind") () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EVar "kind")) (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig false "lenientDir" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError"))))))))
(DFunDef false "lenientDir" ((PVar "skip") (PVar "root") (PVar "names")) (EApp (EApp (EVar "lenientSorted") (EVar "skip")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EApp (EApp (EApp (EVar "lenientCollect") (EVar "skip")) (EVar "root")) (EVar "names")))))
(DTypeSig false "lenientSorted" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "LenientEntry")) (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError")))))))
(DFunDef false "lenientSorted" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "lenientSorted" ((PVar "skip") (PCons (PTuple PWild (PVar "full") (PVar "kind")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "files") (PVar "notes")) (EApp (EApp (EVar "lenientSorted") (EVar "skip")) (EVar "rest"))) (DoExpr (EMatch (EVar "kind") (arm (PCon "LenientFile") () (ETuple (EBinOp "::" (EVar "full") (EVar "files")) (EVar "notes"))) (arm (PCon "LenientBad" (PVar "note")) () (ETuple (EVar "files") (EBinOp "::" (EVar "note") (EVar "notes")))) (arm (PCon "LenientSkip") () (ETuple (EVar "files") (EVar "notes"))) (arm (PCon "LenientDir") () (EMatch (EApp (EVar "Host.listDirRaw") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "files") (EBinOp "::" (EApp (EApp (EVar "fromHostTextAt") (EVar "full")) (EVar "e")) (EVar "notes")))) (arm (PCon "Ok" (PVar "subs")) () (EBlock (DoLet false false (PTuple (PVar "innerFiles") (PVar "innerNotes")) (EApp (EApp (EApp (EVar "lenientDir") (EVar "skip")) (EVar "full")) (EVar "subs"))) (DoExpr (ETuple (EBinOp "++" (EVar "innerFiles") (EVar "files")) (EBinOp "++" (EVar "innerNotes") (EVar "notes"))))))))))))
(DTypeSig true "walkTree" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "IoError")))))))
(DFunDef false "walkTree" ((PVar "keep") (PVar "root")) (EMatch (EApp (EVar "Host.listDirRaw") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (ETuple (EListLit) (EListLit (EApp (EApp (EVar "entryError") (EVar "root")) (EVar "e"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "treeDir") (EVar "keep")) (EVar "root")) (EVar "names")))))
(DTypeAlias false "TreeEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "FileKind"))))
(DTypeSig false "treeCollect" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "List") (TyCon "TreeEntry")))))))
(DFunDef false "treeCollect" ((PVar "keep") (PVar "root") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "root")) (EVar "name"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "keep") (EVar "full"))) (EApp (EVar "go") (EVar "rest")) (EMatch (EApp (EVar "entryKind") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EApp (EVar "Err") (EApp (EApp (EVar "unspeakable") (EVar "full")) (EVar "e")))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "Ok" (PCon "Directory")) () (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EApp (EVar "Ok") (EVar "Directory"))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "Ok" (PVar "kind")) () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EApp (EVar "Ok") (EVar "kind"))) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig false "treeDir" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "IoError"))))))))
(DFunDef false "treeDir" ((PVar "keep") (PVar "root") (PVar "names")) (EApp (EApp (EVar "treeSorted") (EVar "keep")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EApp (EApp (EApp (EVar "treeCollect") (EVar "keep")) (EVar "root")) (EVar "names")))))
(DTypeSig false "treeSorted" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "TreeEntry")) (TyEffect ("FileRead") (Some "e") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "IoError")))))))
(DFunDef false "treeSorted" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "treeSorted" ((PVar "keep") (PCons (PTuple PWild (PVar "full") (PVar "item")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "entries") (PVar "problems")) (EApp (EApp (EVar "treeSorted") (EVar "keep")) (EVar "rest"))) (DoExpr (EMatch (EVar "item") (arm (PCon "Err" (PVar "problem")) () (ETuple (EVar "entries") (EBinOp "::" (EVar "problem") (EVar "problems")))) (arm (PCon "Ok" (PCon "Directory")) () (EMatch (EApp (EVar "Host.listDirRaw") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "Directory")) (EVar "entries")) (EBinOp "::" (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")) (EVar "problems")))) (arm (PCon "Ok" (PVar "subs")) () (EBlock (DoLet false false (PTuple (PVar "innerEntries") (PVar "innerProblems")) (EApp (EApp (EApp (EVar "treeDir") (EVar "keep")) (EVar "full")) (EVar "subs"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "Directory")) (EBinOp "++" (EVar "innerEntries") (EVar "entries"))) (EBinOp "++" (EVar "innerProblems") (EVar "problems")))))))) (arm (PCon "Ok" (PVar "kind")) () (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "kind")) (EVar "entries")) (EVar "problems")))))))
(DTypeSig true "removeTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeTree" ((PVar "path")) (EMatch (EApp (EVar "treeRefusal") (EVar "path")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "InvalidInput")) (EBinOp "++" (EBinOp "++" (ELit (LString "removeTree: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (arm (PCon "None") () (EApp (EVar "removeEntry") (EVar "path")))))
(DTypeSig false "treeRefusal" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "treeRefusal" ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString "the path is empty"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is not an absolute path")))) (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "segments") (EVar "path"))) (EApp (EVar "Some") (ELit (LString "refusing the root directory"))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "part")) (EBinOp "||" (EBinOp "==" (EVar "part") (ELit (LString "."))) (EBinOp "==" (EVar "part") (ELit (LString "..")))))) (EApp (EVar "segments") (EVar "path"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " has a . or .. component")))) (EVar "None"))))))
(DTypeSig false "removeEntry" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeEntry" ((PVar "path")) (EMatch (EApp (EVar "removeFound") (EVar "path")) (arm (PCon "Err" (PVar "e")) ((GBool (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "NotFound")))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PVar "answer") () (EVar "answer"))))
(DTypeSig false "removeFound" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeFound" ((PVar "path")) (EMatch (EApp (EVar "isSymlink") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOENT"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "fromHostTextAt") (EVar "path")) (EVar "e"))))) (arm (PCon "Ok" (PCon "True")) () (EApp (EVar "removeFile") (EVar "path"))) (arm (PCon "Ok" (PCon "False")) () (EMatch (EApp (EVar "stat") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "NotFound")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EApp (EVar "removeDirTree") (EVar "path")) (EApp (EVar "removeFile") (EVar "path"))))))))
(DTypeSig false "removeDirTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "removeDirTree" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "grantOwner") (EVar "path"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listDir") (EVar "path"))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "removeEntries") (EVar "path")) (EVar "names"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "leftBehind") (EVar "path")) (EVar "names"))) (EApp (EVar "Host.removeDirRaw") (EVar "path"))))))))))))))
(DTypeSig false "leftBehind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "IoError")))))
(DFunDef false "leftBehind" ((PVar "path") (PVar "names") (PVar "e")) (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EVar "contains") (ELit (LString "�")))) (EVar "names")) (arm (PCons (PVar "name") PWild) () (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOTEMPTY"))) (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST")))) (EApp (EApp (EApp (EVar "newAt") (EApp (EApp (EVar "join") (EVar "path")) (EVar "name"))) (EVar "InvalidData")) (ELit (LString "the name of this entry is not UTF-8, so no path names it and it is left in place"))) (EApp (EApp (EVar "fromHostTextAt") (EVar "path")) (EVar "e")))) (arm (PList) () (EApp (EApp (EVar "fromHostTextAt") (EVar "path")) (EVar "e")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit"))))))
(DFunDef false "removeEntries" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeEntry") (EApp (EApp (EVar "join") (EVar "dir")) (EVar "name")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))))
(DTypeSig false "grantOwner" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))
(DFunDef false "grantOwner" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileMode") (EVar "path"))) (ELam ((PVar "mode")) (EIf (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 448))) (ELit (LInt 448))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "setFileMode") (EVar "path")) (EApp (EApp (EVar "bitOr") (EVar "mode")) (ELit (LInt 448))))))))
(DTypeSig true "withTempDir" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a"))))))
(DFunDef false "withTempDir" ((PVar "prefix") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "fromHostText")) (EApp (EVar "makeTempDir") (EVar "prefix")))) (ELam ((PVar "dir")) (ELet false (PVar "value") (EApp (EVar "body") (EVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeTree") (EVar "dir"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EVar "value"))))))))))
(DTypeSig true "glob" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "glob" ((PVar "pattern")) (EBlock (DoLet false false (PVar "dirs") (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "pattern"))) (DoExpr (EMatch (EApp (EVar "wildcardIndex") (EVar "pattern")) (arm (PCon "None") () (EMatch (EApp (EVar "stat") (EVar "pattern")) (arm (PCon "Ok" (PVar "st")) () (EApp (EVar "Ok") (EIf (EIf (EVar "dirs") (EFieldAccess (EVar "st") "isDir") (EFieldAccess (EVar "st") "isFile")) (EListLit (EVar "pattern")) (EListLit)))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EListLit))))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "prefix") (EApp (EVar "dirPrefix") (EApp (EApp (EVar "take") (EVar "i")) (EVar "pattern")))) (DoLet false false (PVar "prefixDir") (EIf (EBinOp "==" (EVar "prefix") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "/"))))) (DoLet false false (PVar "own") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "dirs") (EBinOp "/=" (EVar "prefix") (ELit (LString "")))) (EApp (EApp (EVar "matchGlob") (EVar "pattern")) (EVar "prefixDir"))) (EListLit (EVar "prefixDir")) (EListLit))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "paths")) (EBinOp "++" (EVar "own") (EApp (EApp (EMethodRef "filter") (EApp (EVar "matchGlob") (EVar "pattern"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "dropDotSlash") (EVar "prefix"))) (EVar "paths")))))) (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EIf (EVar "dirs") (EVar "FilesAndDirs") (EVar "FilesOnly"))) (EApp (EApp (EVar "globLevels") (EVar "prefix")) (EVar "pattern"))) (EApp (EApp (EApp (EVar "globSkip") (EVar "dirs")) (EVar "prefix")) (EVar "pattern"))) (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (ELit (LString ".")) (EVar "prefix")))))))))))
(DTypeSig false "globLevels" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "globLevels" ((PVar "prefix") (PVar "pattern")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "**"))))) (EApp (EVar "segments") (EVar "pattern"))) (EUnOp "-" (ELit (LInt 1))) (EBinOp "-" (EApp (EMethodRef "length") (EApp (EVar "segments") (EVar "pattern"))) (EApp (EMethodRef "length") (EApp (EVar "segments") (EVar "prefix"))))))
(DTypeSig false "globSkip" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "globSkip" ((PVar "dirs") (PVar "prefix") (PVar "pattern") (PVar "full")) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "dropDotSlash") (EVar "prefix")) (EVar "full"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDotName") (EApp (EVar "segments") (EVar "rel"))) (EApp (EVar "not") (EApp (EApp (EVar "globReaches") (EVar "pattern")) (EVar "rel")))) (EApp (EVar "not") (EBinOp "&&" (EVar "dirs") (EApp (EApp (EVar "matchGlob") (EVar "pattern")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString "/"))))))))))
(DTypeSig false "globReaches" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "globReaches" ((PVar "pattern") (PVar "dir")) (EApp (EApp (EVar "reachSegments") (EApp (EVar "segments") (EVar "pattern"))) (EApp (EVar "segments") (EVar "dir"))))
(DTypeSig false "reachSegments" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "reachSegments" ((PList) (PList)) (EVar "False"))
(DFunDef false "reachSegments" ((PCons PWild PWild) (PList)) (EVar "True"))
(DFunDef false "reachSegments" ((PList) (PCons PWild PWild)) (EVar "False"))
(DFunDef false "reachSegments" ((PCons (PLit (LString "**")) (PVar "ps")) (PCons (PVar "d") (PVar "ds"))) (EBinOp "||" (EApp (EApp (EVar "reachSegments") (EVar "ps")) (EBinOp "::" (EVar "d") (EVar "ds"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "d"))) (EApp (EApp (EVar "reachSegments") (EBinOp "::" (ELit (LString "**")) (EVar "ps"))) (EVar "ds")))))
(DFunDef false "reachSegments" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "d") (PVar "ds"))) (EBinOp "&&" (EApp (EApp (EVar "matchGlob") (EVar "p")) (EVar "d")) (EApp (EApp (EVar "reachSegments") (EVar "ps")) (EVar "ds"))))
(DTypeSig false "isDotName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isDotName" ((PVar "segs")) (EMatch (EApp (EVar "last") (EVar "segs")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")))))
(DTypeSig false "wildcardIndex" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "wildcardIndex" ((PVar "s")) (EMatch (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "*"))) (EVar "s")) (EApp (EApp (EVar "indexOf") (ELit (LString "?"))) (EVar "s"))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EApp (EVar "Some") (EApp (EApp (EMethodRef "min") (EVar "a")) (EVar "b")))) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "None")) () (EApp (EVar "Some") (EVar "a"))) (arm (PTuple (PCon "None") (PVar "b")) () (EVar "b"))))
(DTypeSig false "dirPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirPrefix" ((PVar "head")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "/"))) (EVar "head")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PLit (LInt 0))) () (ELit (LString "/"))) (arm (PCon "Some" (PVar "j")) () (EApp (EApp (EVar "take") (EVar "j")) (EVar "head")))))
(DTypeSig false "dropDotSlash" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropDotSlash" ((PVar "prefix") (PVar "p")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "prefix") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "./"))) (EVar "p"))) (EApp (EApp (EVar "drop") (ELit (LInt 2))) (EVar "p")) (EVar "p")))
(DTypeSig false "filesOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "filesOnly" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "filesOnly" ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "isFile") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "p") (EVar "$sec$s")))) (EApp (EVar "filesOnly") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "filesOnly") (EVar "rest")))))
(DTypeSig true "fixtureFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureFiles" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "walkDir") (EVar "root")))) (ELam ((PVar "paths")) (EApp (EApp (EVar "nonEmptyFiles") (EVar "root")) (EVar "paths")))))
(DTypeSig false "nonEmptyFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nonEmptyFiles" ((PVar "root") (PVar "paths")) (EMatch (EApp (EVar "filesOnly") (EVar "paths")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "toHostText") (EVar "e")))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture files found"))))) (arm (PCon "Ok" (PVar "fs")) () (EApp (EVar "Ok") (EVar "fs")))))
(DTypeSig true "fixtureFilesIn" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureFilesIn" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "names")) (EApp (EApp (EVar "nonEmptyFiles") (EVar "root")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EApp (EVar "join") (EVar "root"))) (EVar "names")))))))
(DTypeSig false "dirsOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dirsOnly" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "dirsOnly" ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "isDir") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "p") (EVar "$sec$s")))) (EApp (EVar "dirsOnly") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "dirsOnly") (EVar "rest")))))
(DTypeSig true "fixtureDirs" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureDirs" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "names")) (EMatch (EApp (EVar "dirsOnly") (EApp (EApp (EMethodRef "map") (EApp (EVar "join") (EVar "root"))) (EVar "names"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "toHostText") (EVar "e")))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture directories found"))))) (arm (PCon "Ok" (PVar "ds")) () (EApp (EVar "Ok") (EVar "ds")))))))
(DTypeSig true "expectUnitCount" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "expectUnitCount" ((PVar "want") (PVar "units")) (EBlock (DoLet false false (PVar "got") (EApp (EMethodRef "length") (EVar "units"))) (DoExpr (EIf (EBinOp "==" (EVar "got") (EVar "want")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "want")))) (ELit (LString " units, found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "got")))) (ELit (LString ""))))))))
(DProp false "Eq FileStat is reflexive and field-discriminating" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "base") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "base") (EVar "base")) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "size" (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "isDir" (EApp (EVar "not") (EVar "b")))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "isFile" (EVar "b"))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "mtime" (EBinOp "+" (EApp (EVar "intToFloat") (EVar "n")) (ELit (LFloat 1.0))))))) (EVar "False"))))))
(DProp false "Debug FileStat separates records that Eq separates" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "x") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n")))))) (DoLet false false (PVar "y") (EVariantUpdate "FileStat" (EVar "x") ((fa "size" (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "debug") (EVar "x")) (EApp (EMethodRef "debug") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n"))))))) (EBinOp "==" (EBinOp "==" (EApp (EMethodRef "debug") (EVar "x")) (EApp (EMethodRef "debug") (EVar "y"))) (EVar "False"))))))
