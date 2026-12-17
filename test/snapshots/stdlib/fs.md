# META
source_lines=1302
stages=DESUGAR,MARK
# SOURCE
{- | Filesystem helpers built on the host file primitives.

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
   [ENGINES](ENGINES.md) for every engine. -}

import core.{Result(..)}
import file_mode.{ownerOnlyMode}
import list.{last, sort, sortOn}
import path.{basename, dirname, joinPath, matchGlob, segments}
import string.{
  contains, drop, endsWith, indexOf, isDigit, isUpperAscii, lastIndexOf, split,
  startsWith, stripPrefix, stripSuffix, take, toChars
}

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
stat : (path : String) -> <FileRead path> Result String FileStat
stat p =
  map
    ((sz, d, f, m) => FileStat { size = sz, isDir = d, isFile = f, mtime = m })
    (mapErr (namePath p) (statFile p))

{- | Whether a path is a directory, or `Err` when the path cannot be
   examined, for instance because it does not exist. -}
export
isDir : (path : String) -> <FileRead path> Result String Bool
isDir p = map (st => st.isDir) (stat p)

{- | Whether a path is a regular file, or `Err` when the path cannot be
   examined, for instance because it does not exist. -}
export
isFile : (path : String) -> <FileRead path> Result String Bool
isFile p = map (st => st.isFile) (stat p)

{- | The size of a file in bytes. -}
export
fileSize : (path : String) -> <FileRead path> Result String Int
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

   A path that cannot be examined is the `Err` of the host, for a missing one
   `"ENOENT: …"`. Use it to branch on all four kinds with one call; when only
   links matter, `isSymlink` alone is enough.

   > entryKind "stdlib"
   Ok Directory
   > entryKind "stdlib/fs.mdk"
   Ok RegularFile
   > entryKind "stdlib/no-such-entry-doctest"
   Err "ENOENT: stdlib/no-such-entry-doctest: No such file or directory" -}
export
entryKind : (path : String) -> <FileRead path> Result String FileKind
entryKind path = do
  link <- mapErr (namePath path) (isSymlink path)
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

   On most hosts `findProgram "sh"` is `Some "/usr/bin/sh"` or `Some "/bin/sh"`. -}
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
  Ok (_, _, True, _) => match fileMode path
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
  let candidate = joinPath base name
  if isProgramFile candidate then Some candidate else None

-- A `PATH` entry made absolute: empty and `.` mean the current directory, which
-- is also where a relative entry starts. None when that cannot be read.
absoluteDir : String -> <Env> Option String
absoluteDir dir =
  if startsWith "/" dir then
    Some dir
  else match currentDir ()
    Err _ => None
    Ok here =>
      Some (if dir == "" || dir == "." then here else joinPath here dir)

-- # Operations

{- | Creates an empty file at `path` only if nothing is there yet: `Ok True`
   when this call created it, `Ok False` when the path already existed, file
   or not. Of several programs creating the same path at once, exactly one
   gets `Ok True`, so the file can serve as a lock or as the claim on a job.
   The new file is readable and writable by its owner only (`0600`).

   `Err` is a failure other than an existing path, such as a missing parent
   directory. -}
export
createNew : (path : String) -> <FileWrite path> Result String Bool
createNew path = createPrivateEntryRaw path False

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
  <FileRead src, FileWrite dst> Result String Unit
copyFile src dst = copyFileRaw src dst

{- | Rewrites the file at `path` with the result of `f` applied to its text.

   `Err` from `f` writes nothing and is returned as `Err "<path>: <e>"`,
   whatever `e` begins with. A failure to read or to write is `Err
   "<TOKEN>: <path>: <message>"`, or `Err "<path>: <message>"` when the host
   text has no token. The file is written only when the new text differs
   from what was read, so an unchanged edit leaves the modification time
   alone. The write is a plain `writeFile`, not a durable replace. -}
export
editFile : (path : String) ->
  (String -> Result String String) ->
  <FileRead path, FileWrite path> Result String Unit
editFile path f = match readFile path
  Err e => Err (namePath path e)
  Ok text => match f text
    Err e => Err (namePath0 path e)
    Ok t =>
      if t == text then Ok () else mapErr (namePath path) (writeFile path t)

{- | Copies the directory `src` to a new directory `dst`, every regular file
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

   > copyTree "stdlib/no-such-copytree-doctest-dir" "/no-such-copytree-doctest-dst"
   Err "ENOENT: stdlib/no-such-copytree-doctest-dir: No such file or directory" -}
export
copyTree : String -> String -> <FileRead, FileWrite> Result String Unit
copyTree src dst =
  if src == "" || dst == "" then
    Err "ENOENT: copyTree: empty path"
  else if fileExists dst || listedInParent dst then
    Err "EEXIST: \{dst}: already exists"
  else match stat src
    Err e => Err (namePath src e)
    Ok st =>
      if not st.isDir then
        Err "ENOTDIR: \{src}: not a directory"
      else do
        dirs <- walkFilesTo FilesAndDirs (-1) (_ => False) src
        files <- walkFiles src
        () <- mapErr (namePath dst) (mkdirAll dst)
        copyEntries "\{optionOr src (stripSuffix "/" src)}/" dst (dirs ++ files)

-- Whether `path` is named in its parent directory. `fileExists` follows
-- links, so it misses a dangling one.
listedInParent : String -> <FileRead> Bool
listedInParent path =
  let bare = withoutTrailingSlashes path
  match listDir (dirname bare)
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
  <FileRead, FileWrite> Result String Unit
copyEntries prefix dst entries0 = go entries0
  where
    go [] = Ok ()
    go (entry :: rest) =
      let rel = optionOr entry (stripPrefix prefix entry)
      -- Bound: a `do` bind on the copy result adds one frame for every entry of the tree.
      -- lint-disable-next-line rule-passthrough-arm
      match copyEntry entry (joinPath dst rel)
        Err e => Err e
        Ok _ => go rest

-- One entry: a directory (listed with a trailing `/`) is created, a file is
-- copied.
copyEntry : String -> String -> <FileRead, FileWrite> Result String Unit
copyEntry from to =
  if endsWith "/" from then
    let dir = optionOr to (stripSuffix "/" to)
    mapErr (namePath dir) (makeDir dir)
  else
    copyFile from to

{- | The error token that opens `e`, or `""` when none does.

   A token is the text before the first `": "` when it is an `E` followed by
   one or more of `A-Z`, `0-9` and `_`. A message from outside this library
   that happens to begin with such a word is read as a token too.

   > errCode "ENOENT: No such file or directory"
   "ENOENT"
   > errCode "No such file or directory"
   "" -}
export
errCode : String -> String
errCode e = match splitCode e
  (code, _) => code

-- `e` as its token (`""` when none) and the message after the token's `": "`.
splitCode : String -> (String, String)
splitCode e = match indexOf ": " e
  None => ("", e)
  Some i =>
    let token = take i e
    if isCodeToken token then (token, drop (i + 2) e) else ("", e)

isCodeToken : String -> Bool
isCodeToken token = match stripPrefix "E" token
  Some rest => rest /= "" && all isCodeChar (toChars rest)
  None => False

isCodeChar : Char -> Bool
isCodeChar c = isUpperAscii c || isDigit c || c == '_'

-- `e` led by `path: `, unless it already starts with the path, as a
-- confinement refusal (`p is outside the granted authority`) does. A token
-- stays first.
namePath : String -> String -> String
namePath path e = match splitCode e
  ("", _) => namePath0 path e
  (code, rest) => "\{code}: \{namePath0 path rest}"

-- `namePath` for an entry a walk listed. `listDir` spells a name that is not
-- UTF-8 with U+FFFD for its bad bytes, and the path that spells names
-- nothing, so its `ENOENT` would blame a file that is there.
entryError : String -> String -> String
entryError full e =
  if contains "\u{fffd}" full && errCode e == "ENOENT" then
    "EILSEQ: \{full}: the name of this entry is not UTF-8, so no path names it"
  else
    namePath full e

namePath0 : String -> String -> String
namePath0 path e =
  if startsWith "\{path}: " e || startsWith "\{path} " e then
    e
  else
    "\{path}: \{e}"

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
   directory in its own parent; `mkdirAllDurably` covers that.

   When `target` is a symbolic link, the rename replaces the link with a
   regular file and the file it named is left as it was. To rewrite that
   file instead, pass `canonicalizePath target` as `target`.

   > replaceDurably "stdlib/no-such-doctest-dir/r.tmp" "stdlib/no-such-doctest-dir/r" "v1"
   Err "ENOENT: stdlib/no-such-doctest-dir/r.tmp: No such file or directory" -}
export
replaceDurably : String ->
  String ->
  String ->
  <FileRead, FileWrite> Result String Unit
replaceDurably staged target content = do
  () <- mapErr
    (namePath staged)
    (writeFileMode staged (keptMode target) content)
  commitStaged staged target

{- | Replaces `target` with the bytes `content`, `0` to `255` each, as
   `replaceDurably` replaces it with a string: a crash leaves either the old
   file or the new one, the new file has the permission bits `target` already
   has or `0600` when it is new, `staged` must be on the same filesystem as
   `target`, and a `target` that is a symbolic link is replaced, not written
   through.

   > replaceDurablyBytes "stdlib/no-such-doctest-dir/r.tmp" "stdlib/no-such-doctest-dir/r" [|118, 49|]
   Err "ENOENT: stdlib/no-such-doctest-dir/r.tmp: No such file or directory" -}
export
replaceDurablyBytes : String ->
  String ->
  Array Int ->
  <FileRead, FileWrite> Result String Unit
replaceDurablyBytes staged target content = do
  -- The empty write leaves `staged` at its mode before any byte of `content`
  -- is written, and the byte write truncates it without changing that mode.
  () <- mapErr (namePath staged) (writeFileMode staged (keptMode target) "")
  () <- mapErr (namePath staged) (writeFileBytes staged content)
  commitStaged staged target

-- Flushes `staged`, renames it onto `target` and flushes `target`'s
-- directory. A failed rename names both paths, as `staged -> target`.
commitStaged : String -> String -> <FileRead, FileWrite> Result String Unit
commitStaged staged target = do
  () <- mapErr (namePath staged) (fsync staged)
  () <- mapErr (renameError staged target) (rename staged target)
  let dir = dirname target
  mapErr (namePath dir) (fsync dir)

-- A failed `rename` of `staged` onto `target`: `rename` names `staged`, and
-- the message names both, as `staged -> target`, behind the token.
renameError : String -> String -> String -> String
renameError staged target e = namePath "\{staged} -> \{target}" (unnamed e)

-- `e` without the path it names: the text after its last `": "`, which the
-- host's own message never holds, behind the token when it has one.
unnamed : String -> String
unnamed e =
  let (code, rest) = splitCode e
  let text = textAfterLastColon rest
  if code == "" then text else "\{code}: \{text}"

textAfterLastColon : String -> String
textAfterLastColon rest = match lastIndexOf ": " rest
  Some i => drop (i + 2) rest
  None => rest

-- The permission bits of `target`, or the owner-only mode for a new file.
keptMode : String -> <FileRead> Int
keptMode target = match fileMode target
  Ok mode => bitAnd mode 511
  Err _ => ownerOnlyMode

{- | Creates a directory and every missing parent, like `mkdir -p`.

   A directory that already exists, or a link to one, is not an error. A
   path that holds anything else (a regular file, a dangling link, a link to
   a file) is an `Err` carrying the host's `EEXIST` text, as `mkdir -p`
   reports it. A path below a regular file is an `ENOTDIR` `Err`. A path
   below a dangling link is an `ENOENT` `Err`, not the link's `EEXIST`. The
   `Err` names `path`, as `"<TOKEN>: <path>: <message>"`. -}
export
mkdirAll : String -> <FileRead, FileWrite> Result String Unit
mkdirAll path = mapErr (e => namePath path (unnamed e)) (makeDirs path)

-- `mkdirAll` before its `Err` is renamed for `path`: a failure while making a
-- parent names that parent, which the walk reads codes from.
makeDirs : String -> <FileRead, FileWrite> Result String Unit
makeDirs path =
  if path == "" || path == "." || path == "/" then
    Ok ()
  else match makeDir path
    Ok _ => Ok ()
    Err e => match errCode e
      "EEXIST" => existingDir path e
      "ENOENT" => match makeDirs (dirname path)
        Ok _ => match makeDir path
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
{- | Creates a directory and every missing parent, like `mkdirAll`, and
   makes each directory it creates durable by flushing that directory's
   parent right after creating it.

   An existing directory is left alone and nothing is flushed. Anything else
   at the path is answered as `mkdirAll` answers it.

   Known limit: a directory that already exists is taken to be durable.
   That is false for a directory whose creator stopped between creating it
   and flushing its parent. A later call finds it present and skips the
   flush, so a crash after that can still lose it.

   > mkdirAllDurably "/dev/null"
   Err "EEXIST: /dev/null: File exists"
   > mkdirAllDurably "/dev/null/sub"
   Err "ENOTDIR: /dev/null/sub: Not a directory" -}
export
mkdirAllDurably : String -> <FileRead, FileWrite> Result String Unit
mkdirAllDurably path = match durableWalk path
  Ok () => Ok ()
  Err (Unmade e) => Err e
  Err (Unflushed e) => Err e

-- Both constructors are failures: which step failed decides whether the walk goes on.
-- lint-disable-next-line rule-clone-type
data DurableErr = Unmade String | Unflushed String

-- A failed flush below means nothing further is created; a failed creation below means `path`'s own `mkdirAll` answer is the verdict.
durableWalk : String -> <FileRead, FileWrite> Result DurableErr Unit
durableWalk path =
  if path == "" || path == "." || path == "/" || isDir path == Ok True then
    Ok ()
  else match durableWalk (dirname path)
    Ok () => match mkdirAll path
      Err e => Err (Unmade e)
      Ok () => match fsync (dirname path)
        Err e => Err (Unflushed (namePath (dirname path) e))
        Ok () => Ok ()
    Err (Unflushed e) => Err (Unflushed e)
    Err (Unmade pe) => match mkdirAll path
      Err e => Err (Unmade e)
      Ok () => Err (Unmade pe)

{- | Every path under a directory, files and subdirectories both, depth
   first.

   Each result is the full path, joined onto `root`. `Err` on the first
   directory that cannot be read or entry that cannot be examined. The `Err`
   names the path that failed, as `"<TOKEN>: <path>: <message>"`, or
   `"<path>: <message>"` when the host text has no token. -}
export
walkDir : String -> <FileRead> Result String (List String)
walkDir root = do
  entries <- mapErr (namePath root) (listDir root)
  walkEntries root entries

-- Each directory's result is built forward, so no pass is as deep as the
-- tree's total entry count: `run` has no tail calls, and a depth-limited
-- evaluator would otherwise overflow on a large tree.  The explicit `match`
-- chain, not a `do` block, keeps the per-entry frame count of a flat directory
-- at its current limit.
walkEntries : String -> List String -> <FileRead> Result String (List String)
walkEntries _ [] = Ok []
-- lint-disable-next-line rule-bind-chain-to-do
walkEntries root (name :: rest) =
  let full = joinPath root name
  -- Bound: a `do` chain costs more frames per entry on the widest directory `run` can walk.
  match stat full
    Err e => Err (namePath full e)
    Ok st =>
      -- Bound: a `do` bind on the `stat` result adds one frame for every entry of the directory.
      if st.isDir then match listDir full
        Err e => Err (namePath full e)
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

   > walkFiles "stdlib/no-such-walk-doctest-dir"
   Err "ENOENT: stdlib/no-such-walk-doctest-dir: No such file or directory" -}
export
walkFiles : String -> <FileRead> Result String (List String)
walkFiles root = walkFilesSkipping (_ => False) root

{- | `walkFiles`, but a directory whose path satisfies `skip` is not entered.

   The path the predicate sees is the one `walkFiles` would report for that
   directory, joined onto `root`. `root` itself is never tested, so a
   predicate that holds for it still walks it.
   An `Err` has the shape `walkFiles` gives it.

   > walkFilesSkipping (_ => True) "stdlib/no-such-walk-doctest-dir"
   Err "ENOENT: stdlib/no-such-walk-doctest-dir: No such file or directory" -}
export
walkFilesSkipping : (String -> Bool) ->
  String ->
  <FileRead> Result String (List String)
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
  (String -> Bool) ->
  String ->
  <FileRead> Result String (List String)
walkFilesTo kind levels skip root = match listDir root
  Err e => Err (namePath root e)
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
  (String -> Bool) ->
  String ->
  List String ->
  <FileRead> Result String (List WalkEntry)
collectEntries kind levels skip root names0 = go names0
  where
    go [] = Ok []
    -- A `do` chain would cost more frames per entry than the explicit `match` chain, as walkDirSorted notes.
    -- lint-disable-next-line rule-bind-chain-to-do
    go (name :: rest) =
      let full = joinPath root name
      match stat full
        Err e => Err (entryError full e)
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
  (String -> Bool) ->
  String ->
  List String ->
  <FileRead> Result String (List String)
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
  (String -> Bool) ->
  List WalkEntry ->
  <FileRead> Result String (List String)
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
        else match listDir full
          Err e => Err (namePath full e)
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

   > walkFilesLenient "stdlib/no-such-walk-doctest-dir"
   ([], ["ENOENT: stdlib/no-such-walk-doctest-dir: No such file or directory"]) -}
export
walkFilesLenient : String -> <FileRead> (List String, List String)
walkFilesLenient root = walkFilesLenientSkipping (_ => False) root

{- | `walkFilesLenient`, but a directory whose path satisfies `skip` is not
   entered, as `walkFilesSkipping` skips one: the predicate sees the path
   joined onto `root`, and `root` itself is never tested. A skipped
   directory adds no files and no messages.

   > walkFilesLenientSkipping (_ => True) "stdlib/no-such-walk-doctest-dir"
   ([], ["ENOENT: stdlib/no-such-walk-doctest-dir: No such file or directory"]) -}
export
walkFilesLenientSkipping : (String -> Bool) ->
  String ->
  <FileRead> (List String, List String)
walkFilesLenientSkipping skip root = match listDir root
  Err e => ([], [namePath root e])
  Ok names => lenientDir skip root names

-- What `walkFilesLenient` does with an entry: list it, enter it, report a
-- message about it, or leave it out (a link to a directory, a socket).
data LenientKind = LenientFile | LenientDir | LenientBad String | LenientSkip

-- An entry as (sort key, full path, kind). The key is the one `walkFilesTo`
-- sorts by, so the two walks list files in the same order.
type LenientEntry = (String, String, LenientKind)

lenientKind : String -> <FileRead> LenientKind
lenientKind full = match isSymlink full
  Err e => LenientBad (entryError full e)
  Ok linked => match stat full
    Err e => LenientBad (entryError full e)
    Ok st =>
      if st.isFile then
        LenientFile
      else if st.isDir && not linked then
        LenientDir
      else
        LenientSkip

lenientCollect : (String -> Bool) ->
  String ->
  List String ->
  <FileRead> List LenientEntry
lenientCollect skip root names = go names
  where
    go [] = []
    go (name :: rest) =
      let full = joinPath root name
      match lenientKind full
        LenientSkip => go rest
        LenientDir =>
          if skip full then
            go rest
          else
            ("\{name}/", full, LenientDir) :: go rest
        kind => (name, full, kind) :: go rest

lenientDir : (String -> Bool) ->
  String ->
  List String ->
  <FileRead> (List String, List String)
lenientDir skip root names =
  lenientSorted
    skip
    (sortOn ((key, _, _) => key) (lenientCollect skip root names))

lenientSorted : (String -> Bool) ->
  List LenientEntry ->
  <FileRead> (List String, List String)
lenientSorted _ [] = ([], [])
lenientSorted skip ((_, full, kind) :: rest) =
  let (files, notes) = lenientSorted skip rest
  match kind
    LenientFile => (full :: files, notes)
    LenientBad note => (files, note :: notes)
    LenientSkip => (files, notes)
    LenientDir => match listDir full
      Err e => (files, namePath full e :: notes)
      Ok subs =>
        let (innerFiles, innerNotes) = lenientDir skip full subs
        (innerFiles ++ files, innerNotes ++ notes)

{- | One thing a `walkTree` could not read: the path, the host's error token
   and the host's message.

   `path` is the path as the walk joined it onto the root. `code` is the token
   `errCode` reads, or `""` when the host gave none. `detail` is the host's
   text with neither the token nor the path. -}
public export data WalkProblem = WalkProblem {
  path : String,
  code : String,
  detail : String,
} deriving (Eq, Debug)

{- | Every entry under `root` with its `FileKind`, and a `WalkProblem` for each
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

   > fst (walkTree (_ => True) "stdlib/no-such-walk-doctest-dir")
   []
   > map (p => (p.path, p.code)) (snd (walkTree (_ => True) "stdlib/no-such-walk-doctest-dir"))
   [("stdlib/no-such-walk-doctest-dir", "ENOENT")] -}
export
walkTree : (String -> Bool) ->
  String ->
  <FileRead> (List (String, FileKind), List WalkProblem)
walkTree keep root = match listDir root
  Err e => ([], [walkProblem root e])
  Ok names => treeDir keep root names

-- The problem for `e`, the host's text about `full`. `entryError` leaves the
-- token first and the path next, unless the host text never named the path,
-- so the order of the two tells which is which.
walkProblem : String -> String -> WalkProblem
walkProblem full e =
  let msg = entryError full e
  match stripAfterPath full msg
    Some detail => WalkProblem { path = full, code = "", detail = detail }
    None =>
      let (code, rest) = splitCode msg
      WalkProblem {
        path = full,
        code = code,
        detail = optionOr rest (stripAfterPath full rest),
      }

stripAfterPath : String -> String -> Option String
stripAfterPath full msg = match stripPrefix "\{full}: " msg
  Some rest => Some rest
  None => stripPrefix "\{full} " msg

-- An entry as (sort key, full path, its kind or the problem with it), keyed as
-- `walkFilesTo` keys.
type TreeEntry = (String, String, Result WalkProblem FileKind)

treeCollect : (String -> Bool) ->
  String ->
  List String ->
  <FileRead> List TreeEntry
treeCollect keep root names = go names
  where
    go [] = []
    go (name :: rest) =
      let full = joinPath root name
      if not (keep full) then
        go rest
      else match entryKind full
        Err e => (name, full, Err (walkProblem full e)) :: go rest
        Ok Directory => ("\{name}/", full, Ok Directory) :: go rest
        Ok kind => (name, full, Ok kind) :: go rest

treeDir : (String -> Bool) ->
  String ->
  List String ->
  <FileRead> (List (String, FileKind), List WalkProblem)
treeDir keep root names =
  treeSorted keep (sortOn ((key, _, _) => key) (treeCollect keep root names))

treeSorted : (String -> Bool) ->
  List TreeEntry ->
  <FileRead> (List (String, FileKind), List WalkProblem)
treeSorted _ [] = ([], [])
treeSorted keep ((_, full, item) :: rest) =
  let (entries, problems) = treeSorted keep rest
  match item
    Err problem => (entries, problem :: problems)
    Ok Directory => match listDir full
      Err e => ((full, Directory) :: entries, walkProblem full e :: problems)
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
   exist, as for `rm -rf`. An `Err` names the entry that failed, as
   `walkFiles` does, and the entries not yet reached stay. An entry whose
   name is not UTF-8 has no path a `String` can spell, so it stays, and the
   `Err` (`EILSEQ`) names it as `listDir` reads it.

   The path must be absolute and name something below `/`: `""`, `"/"`, a
   relative path and a path with a `.` or `..` component are refused with an
   `Err`, and nothing is touched.

   > removeTree ""
   Err "EINVAL: removeTree: the path is empty"
   > removeTree "/"
   Err "EINVAL: removeTree: refusing the root directory"
   > removeTree "tmp/x"
   Err "EINVAL: removeTree: tmp/x is not an absolute path"
   > removeTree "/tmp/../x"
   Err "EINVAL: removeTree: /tmp/../x has a . or .. component"
   > removeTree "/tmp/medaka-doctest-no-such-tree"
   Ok () -}
export
removeTree : String -> <FileRead, FileWrite> Result String Unit
removeTree path = match treeRefusal path
  Some why => Err "EINVAL: removeTree: \{why}"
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

-- A missing entry is already removed. A link is removed itself, whatever it
-- points at.
removeEntry : String -> <FileRead, FileWrite> Result String Unit
removeEntry path = match isSymlink path
  Err e => if errCode e == "ENOENT" then Ok () else Err (namePath path e)
  Ok True => mapErr (namePath path) (removeFile path)
  Ok False => match stat path
    Err e => if errCode e == "ENOENT" then Ok () else Err (namePath path e)
    Ok st =>
      if st.isDir then
        removeDirTree path
      else
        mapErr (namePath path) (removeFile path)

removeDirTree : String -> <FileRead, FileWrite> Result String Unit
removeDirTree path = do
  () <- grantOwner path
  names <- mapErr (namePath path) (listDir path)
  () <- removeEntries path names
  mapErr (leftBehind path names) (removeDir path)

-- A name that is not UTF-8 is listed with U+FFFD for its bad bytes. The path
-- that spells is not the entry, which therefore read as already removed and
-- is what keeps the directory from being removed.
leftBehind : String -> List String -> String -> String
leftBehind path names e = match filter (contains "\u{fffd}") names
  name :: _ =>
    if errCode e == "ENOTEMPTY" || errCode e == "EEXIST" then
      "EILSEQ: \{joinPath path name}: the name of this entry is not UTF-8, so no path names it and it is left in place"
    else
      namePath path e
  [] => namePath path e

removeEntries : String ->
  List String ->
  <FileRead, FileWrite> Result String Unit
removeEntries _ [] = Ok ()
removeEntries dir (name :: rest) = do
  () <- removeEntry (joinPath dir name)
  removeEntries dir rest

-- The owner needs read, write and search on a directory to empty it.
grantOwner : String -> <FileRead, FileWrite> Result String Unit
grantOwner path = do
  mode <- mapErr (namePath path) (fileMode path)
  if bitAnd mode 0o700 == 0o700 then
    Ok ()
  else
    mapErr (namePath path) (setFileMode path (bitOr mode 0o700))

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
  <FileRead, FileWrite | e> Result String a
withTempDir prefix body = do
  dir <- makeTempDir prefix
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

   > glob "stdlib/no-such-glob-doctest-dir/*.mdk"
   Err "ENOENT: stdlib/no-such-glob-doctest-dir: No such file or directory"
   > glob "no-such-glob-doctest-file"
   Ok [] -}
export
glob : String -> <FileRead> Result String (List String)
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

filesOnly : List String -> <FileRead> Result String (List String)
filesOnly [] = Ok []
filesOnly (p :: rest) = match isFile p
  Err e => Err (namePath p e)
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
  paths <- walkDir root
  nonEmptyFiles root paths

-- The regular files among `paths`, each a path under `root`, or the floor `Err`.
nonEmptyFiles : String -> List String -> <FileRead> Result String (List String)
nonEmptyFiles root paths = match filesOnly paths
  Err e => Err e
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
  names <- mapErr (namePath root) (listDir root)
  nonEmptyFiles root (sort (map (joinPath root) names))

dirsOnly : List String -> <FileRead> Result String (List String)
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
  names <- mapErr (namePath root) (listDir root)
  match dirsOnly (map (joinPath root) names)
    Err e => Err e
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
(DUse false (UseGroup ("core") ((mem "Result" true))))
(DUse false (UseGroup ("file_mode") ((mem "ownerOnlyMode" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "dirname" false) (mem "joinPath" false) (mem "matchGlob" false) (mem "segments" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "drop" false) (mem "endsWith" false) (mem "indexOf" false) (mem "isDigit" false) (mem "isUpperAscii" false) (mem "lastIndexOf" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "take" false) (mem "toChars" false))))
(DData Public "FileStat" () ((variant "FileStat" (ConNamed (field "size" (TyCon "Int")) (field "isDir" (TyCon "Bool")) (field "isFile" (TyCon "Bool")) (field "mtime" (TyCon "Float"))))) ())
(DImpl true "Eq" ((TyCon "FileStat")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FileStat" ((rf "size" (PVar "$der$a0")) (rf "isDir" (PVar "$der$a1")) (rf "isFile" (PVar "$der$a2")) (rf "mtime" (PVar "$der$a3"))) false) (PRec "FileStat" ((rf "size" (PVar "$der$b0")) (rf "isDir" (PVar "$der$b1")) (rf "isFile" (PVar "$der$b2")) (rf "mtime" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "FileStat")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FileStat" ((rf "size" (PVar "$der$a0")) (rf "isDir" (PVar "$der$a1")) (rf "isFile" (PVar "$der$a2")) (rf "mtime" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FileStat {")) (ELit (LString " size = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", isDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", isFile = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mtime = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "stat" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FileStat")))))
(DFunDef false "stat" ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "sz") (PVar "d") (PVar "f") (PVar "m"))) (ERecordCreate "FileStat" ((fa "size" (EVar "sz")) (fa "isDir" (EVar "d")) (fa "isFile" (EVar "f")) (fa "mtime" (EVar "m")))))) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "p"))) (EApp (EVar "statFile") (EVar "p")))))
(DTypeSig true "isDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "isDir" ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "isDir"))) (EApp (EVar "stat") (EVar "p"))))
(DTypeSig true "isFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "isFile" ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "isFile"))) (EApp (EVar "stat") (EVar "p"))))
(DTypeSig true "fileSize" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "fileSize" ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "size"))) (EApp (EVar "stat") (EVar "p"))))
(DData Public "FileKind" () ((variant "RegularFile" (ConPos)) (variant "Directory" (ConPos)) (variant "SymbolicLink" (ConPos)) (variant "SpecialFile" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FileKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegularFile") (PCon "RegularFile")) () (EVar "True")) (arm (PTuple (PCon "Directory") (PCon "Directory")) () (EVar "True")) (arm (PTuple (PCon "SymbolicLink") (PCon "SymbolicLink")) () (EVar "True")) (arm (PTuple (PCon "SpecialFile") (PCon "SpecialFile")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FileKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RegularFile") () (ELit (LString "RegularFile"))) (arm (PCon "Directory") () (ELit (LString "Directory"))) (arm (PCon "SymbolicLink") () (ELit (LString "SymbolicLink"))) (arm (PCon "SpecialFile") () (ELit (LString "SpecialFile")))))))
(DTypeSig true "entryKind" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FileKind")))))
(DFunDef false "entryKind" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "isSymlink") (EVar "path")))) (ELam ((PVar "link")) (EIf (EVar "link") (EApp (EVar "Ok") (EVar "SymbolicLink")) (EApp (EApp (EVar "map") (EVar "kindOfStat")) (EApp (EVar "stat") (EVar "path")))))))
(DTypeSig false "kindOfStat" (TyFun (TyCon "FileStat") (TyCon "FileKind")))
(DFunDef false "kindOfStat" ((PVar "st")) (EIf (EFieldAccess (EVar "st") "isDir") (EVar "Directory") (EIf (EFieldAccess (EVar "st") "isFile") (EVar "RegularFile") (EIf (EVar "otherwise") (EVar "SpecialFile") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "findProgram" (TyFun (TyCon "String") (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProgram" ((PVar "name")) (EIf (EBinOp "==" (EVar "name") (ELit (LString ""))) (EVar "None") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "name")) (EIf (EApp (EVar "isProgramFile") (EVar "name")) (EApp (EVar "Some") (EVar "name")) (EVar "None")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "name")) (EApp (EApp (EVar "programIn") (ELit (LString "."))) (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "getEnv") (ELit (LString "PATH")))) (ELam ((PVar "searchPath")) (EApp (EApp (EVar "firstProgram") (EVar "name")) (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "searchPath")))))))))
(DTypeSig false "isProgramFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Bool"))))
(DFunDef false "isProgramFile" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "True") PWild)) () (EMatch (EApp (EVar "fileMode") (EVar "path")) (arm (PCon "Ok" (PVar "mode")) () (EBinOp "/=" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 73))) (ELit (LInt 0)))) (arm (PCon "Err" PWild) () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "firstProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstProgram" (PWild (PList)) (EVar "None"))
(DFunDef false "firstProgram" ((PVar "name") (PCons (PVar "dir") (PVar "rest"))) (EMatch (EApp (EApp (EVar "programIn") (EVar "dir")) (EVar "name")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EVar "firstProgram") (EVar "name")) (EVar "rest")))))
(DTypeSig false "programIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "programIn" ((PVar "dir") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "absoluteDir") (EVar "dir"))) (ELam ((PVar "base")) (ELet false (PVar "candidate") (EApp (EApp (EVar "joinPath") (EVar "base")) (EVar "name")) (EIf (EApp (EVar "isProgramFile") (EVar "candidate")) (EApp (EVar "Some") (EVar "candidate")) (EVar "None"))))))
(DTypeSig false "absoluteDir" (TyFun (TyCon "String") (TyEffect ("Env") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "absoluteDir" ((PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EApp (EVar "Some") (EVar "dir")) (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "here")) () (EApp (EVar "Some") (EIf (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EVar "here") (EApp (EApp (EVar "joinPath") (EVar "here")) (EVar "dir"))))))))
(DTypeSig true "createNew" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "createNew" ((PVar "path")) (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "False")))
(DTypeSig true "copyFile" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileRead" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "copyFile" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "copyFileRaw") (EVar "src")) (EVar "dst")))
(DTypeSig true "editFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyEffect ((atom "FileRead" (name "path")) (atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "editFile" ((PVar "path") (PVar "f")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "f") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath0") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "t")) () (EIf (EBinOp "==" (EVar "t") (EVar "text")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "t")))))))))
(DTypeSig true "copyTree" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "copyTree" ((PVar "src") (PVar "dst")) (EIf (EBinOp "||" (EBinOp "==" (EVar "src") (ELit (LString ""))) (EBinOp "==" (EVar "dst") (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "ENOENT: copyTree: empty path"))) (EIf (EBinOp "||" (EApp (EVar "fileExists") (EVar "dst")) (EApp (EVar "listedInParent") (EVar "dst"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": already exists")))) (EMatch (EApp (EVar "stat") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "src")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EApp (EVar "not") (EFieldAccess (EVar "st") "isDir")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EVar "src"))) (ELit (LString ": not a directory")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EVar "FilesAndDirs")) (EUnOp "-" (ELit (LInt 1)))) (ELam (PWild) (EVar "False"))) (EVar "src"))) (ELam ((PVar "dirs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "walkFiles") (EVar "src"))) (ELam ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "dst"))) (EApp (EVar "mkdirAll") (EVar "dst")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "copyEntries") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "src")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "src"))))) (ELit (LString "/")))) (EVar "dst")) (EBinOp "++" (EVar "dirs") (EVar "files")))))))))))))))))
(DTypeSig false "listedInParent" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Bool"))))
(DFunDef false "listedInParent" ((PVar "path")) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "withoutTrailingSlashes") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "listDir") (EApp (EVar "dirname") (EVar "bare"))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EVar "elem") (EApp (EVar "basename") (EVar "bare"))) (EVar "names"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DTypeSig false "withoutTrailingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutTrailingSlashes" ((PVar "path")) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "shorter")) () (EApp (EVar "withoutTrailingSlashes") (EVar "shorter"))) (arm (PCon "None") () (EVar "path"))))
(DTypeSig false "copyEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "copyEntries" ((PVar "prefix") (PVar "dst") (PVar "entries0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "entry") (PVar "rest"))) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "optionOr") (EVar "entry")) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "entry")))) (DoExpr (EMatch (EApp (EApp (EVar "copyEntry") (EVar "entry")) (EApp (EApp (EVar "joinPath") (EVar "dst")) (EVar "rel"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "entries0"))))
(DTypeSig false "copyEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "copyEntry" ((PVar "from") (PVar "to")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "from")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (EVar "to")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "to")))) (DoExpr (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "dir"))) (EApp (EVar "makeDir") (EVar "dir"))))) (EApp (EApp (EVar "copyFile") (EVar "from")) (EVar "to"))))
(DTypeSig true "errCode" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "errCode" ((PVar "e")) (EMatch (EApp (EVar "splitCode") (EVar "e")) (arm (PTuple (PVar "code") PWild) () (EVar "code"))))
(DTypeSig false "splitCode" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitCode" ((PVar "e")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ": "))) (EVar "e")) (arm (PCon "None") () (ETuple (ELit (LString "")) (EVar "e"))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EVar "take") (EVar "i")) (EVar "e"))) (DoExpr (EIf (EApp (EVar "isCodeToken") (EVar "token")) (ETuple (EVar "token") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "e"))) (ETuple (ELit (LString "")) (EVar "e"))))))))
(DTypeSig false "isCodeToken" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCodeToken" ((PVar "token")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "E"))) (EVar "token")) (arm (PCon "Some" (PVar "rest")) () (EBinOp "&&" (EBinOp "/=" (EVar "rest") (ELit (LString ""))) (EApp (EApp (EVar "all") (EVar "isCodeChar")) (EApp (EVar "toChars") (EVar "rest"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isCodeChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCodeChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isUpperAscii") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DTypeSig false "namePath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namePath" ((PVar "path") (PVar "e")) (EMatch (EApp (EVar "splitCode") (EVar "e")) (arm (PTuple (PLit (LString "")) PWild) () (EApp (EApp (EVar "namePath0") (EVar "path")) (EVar "e"))) (arm (PTuple (PVar "code") (PVar "rest")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "namePath0") (EVar "path")) (EVar "rest")))) (ELit (LString ""))))))
(DTypeSig false "entryError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryError" ((PVar "full") (PVar "e")) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "�"))) (EVar "full")) (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOENT")))) (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString ": the name of this entry is not UTF-8, so no path names it"))) (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e"))))
(DTypeSig false "namePath0" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namePath0" ((PVar "path") (PVar "e")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": ")))) (EVar "e")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " ")))) (EVar "e"))) (EVar "e") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))
(DTypeSig true "replaceDurably" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceDurably" ((PVar "staged") (PVar "target") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "staged"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EApp (EVar "keptMode") (EVar "target"))) (EVar "content")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "commitStaged") (EVar "staged")) (EVar "target")))))))
(DTypeSig true "replaceDurablyBytes" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceDurablyBytes" ((PVar "staged") (PVar "target") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "staged"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EApp (EVar "keptMode") (EVar "target"))) (ELit (LString ""))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "staged"))) (EApp (EApp (EVar "writeFileBytes") (EVar "staged")) (EVar "content")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "commitStaged") (EVar "staged")) (EVar "target")))))))))))
(DTypeSig false "commitStaged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "commitStaged" ((PVar "staged") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "staged"))) (EApp (EVar "fsync") (EVar "staged")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "renameError") (EVar "staged")) (EVar "target"))) (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "target")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (ELet false (PVar "dir") (EApp (EVar "dirname") (EVar "target")) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "dir"))) (EApp (EVar "fsync") (EVar "dir")))))))))))))
(DTypeSig false "renameError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "renameError" ((PVar "staged") (PVar "target") (PVar "e")) (EApp (EApp (EVar "namePath") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "staged"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EApp (EVar "unnamed") (EVar "e"))))
(DTypeSig false "unnamed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unnamed" ((PVar "e")) (EBlock (DoLet false false (PTuple (PVar "code") (PVar "rest")) (EApp (EVar "splitCode") (EVar "e"))) (DoLet false false (PVar "text") (EApp (EVar "textAfterLastColon") (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LString ""))) (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))))
(DTypeSig false "textAfterLastColon" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "textAfterLastColon" ((PVar "rest")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString ": "))) (EVar "rest")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "rest"))) (arm (PCon "None") () (EVar "rest"))))
(DTypeSig false "keptMode" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Int"))))
(DFunDef false "keptMode" ((PVar "target")) (EMatch (EApp (EVar "fileMode") (EVar "target")) (arm (PCon "Ok" (PVar "mode")) () (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 511)))) (arm (PCon "Err" PWild) () (EVar "ownerOnlyMode"))))
(DTypeSig true "mkdirAll" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "mkdirAll" ((PVar "path")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EApp (EApp (EVar "namePath") (EVar "path")) (EApp (EVar "unnamed") (EVar "e"))))) (EApp (EVar "makeDirs") (EVar "path"))))
(DTypeSig false "makeDirs" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "makeDirs" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EBinOp "==" (EVar "path") (ELit (LString ".")))) (EBinOp "==" (EVar "path") (ELit (LString "/")))) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "makeDir") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "errCode") (EVar "e")) (arm (PLit (LString "EEXIST")) () (EApp (EApp (EVar "existingDir") (EVar "path")) (EVar "e"))) (arm (PLit (LString "ENOENT")) () (EMatch (EApp (EVar "makeDirs") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "makeDir") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e2")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e2")) (ELit (LString "EEXIST"))) (EApp (EApp (EVar "existingDir") (EVar "path")) (EVar "e2")) (EApp (EVar "Err") (EVar "e2")))))) (arm (PCon "Err" (PVar "pe")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "pe")) (ELit (LString "EEXIST"))) (EApp (EVar "Err") (EVar "e")) (EApp (EVar "Err") (EVar "pe")))))) (arm PWild () (EApp (EVar "Err") (EVar "e"))))))))
(DTypeSig false "existingDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "existingDir" ((PVar "path") (PVar "e")) (EMatch (EApp (EVar "isDir") (EVar "path")) (arm (PCon "Ok" (PCon "True")) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig true "mkdirAllDurably" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "mkdirAllDurably" ((PVar "path")) (EMatch (EApp (EVar "durableWalk") (EVar "path")) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PCon "Unmade" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Err" (PCon "Unflushed" (PVar "e"))) () (EApp (EVar "Err") (EVar "e")))))
(DData Private "DurableErr" () ((variant "Unmade" (ConPos (TyCon "String"))) (variant "Unflushed" (ConPos (TyCon "String")))) ())
(DTypeSig false "durableWalk" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "DurableErr")) (TyCon "Unit")))))
(DFunDef false "durableWalk" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EBinOp "==" (EVar "path") (ELit (LString ".")))) (EBinOp "==" (EVar "path") (ELit (LString "/")))) (EBinOp "==" (EApp (EVar "isDir") (EVar "path")) (EApp (EVar "Ok") (EVar "True")))) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "durableWalk") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "mkdirAll") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "fsync") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unflushed") (EApp (EApp (EVar "namePath") (EApp (EVar "dirname") (EVar "path"))) (EVar "e"))))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (ELit LUnit))))))) (arm (PCon "Err" (PCon "Unflushed" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "Unflushed") (EVar "e")))) (arm (PCon "Err" (PCon "Unmade" (PVar "pe"))) () (EMatch (EApp (EVar "mkdirAll") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "pe")))))))))
(DTypeSig true "walkDir" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkDir" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "root"))) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "entries")) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "entries")))))
(DTypeSig false "walkEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkEntries" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "walkEntries" ((PVar "root") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "subs")) () (EMatch (EApp (EApp (EVar "walkEntries") (EVar "full")) (EVar "subs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "inner")) () (EApp (EApp (EVar "map") (ELam ((PVar "after")) (EBinOp "::" (EVar "full") (EBinOp "++" (EVar "inner") (EVar "after"))))) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "rest"))))))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "rest")))))))))
(DTypeSig true "walkFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkFiles" ((PVar "root")) (EApp (EApp (EVar "walkFilesSkipping") (ELam (PWild) (EVar "False"))) (EVar "root")))
(DTypeSig true "walkFilesSkipping" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkFilesSkipping" ((PVar "skip") (PVar "root")) (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EVar "FilesOnly")) (EUnOp "-" (ELit (LInt 1)))) (EVar "skip")) (EVar "root")))
(DData Private "WalkKind" () ((variant "FilesOnly" (ConPos)) (variant "FilesAndDirs" (ConPos))) ())
(DTypeSig false "listsDirs" (TyFun (TyCon "WalkKind") (TyCon "Bool")))
(DFunDef false "listsDirs" ((PCon "FilesOnly")) (EVar "False"))
(DFunDef false "listsDirs" ((PCon "FilesAndDirs")) (EVar "True"))
(DTypeSig false "walkFilesTo" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "walkFilesTo" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "root")) (EVar "e")))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EApp (EApp (EVar "walkDirSorted") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EVar "root")) (EVar "names")))))
(DTypeAlias false "WalkEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyCon "Bool")))
(DTypeSig false "collectEntries" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WalkEntry"))))))))))
(DFunDef false "collectEntries" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root") (PVar "names0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EIf (EBinOp "||" (EApp (EVar "skip") (EVar "full")) (EBinOp "&&" (EBinOp "==" (EVar "levels") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EVar "listsDirs") (EVar "kind"))))) (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EVar "True")) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))) (EIf (EFieldAccess (EVar "st") "isFile") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EVar "False")) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "names0"))))
(DTypeSig false "walkDirSorted" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "walkDirSorted" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root") (PVar "names")) (EBlock (DoLet false false (PVar "collected") (EApp (EApp (EApp (EApp (EApp (EVar "collectEntries") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EVar "root")) (EVar "names"))) (DoExpr (EMatch (EVar "collected") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EVar "walkSorted") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EVar "entries"))))))))
(DTypeSig false "walkSorted" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "WalkEntry")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "walkSorted" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PTuple PWild (PVar "full") (PVar "isDirectory")) (PVar "rest"))) (EIf (EVar "isDirectory") (EIf (EBinOp "&&" (EApp (EVar "listsDirs") (EVar "kind")) (EBinOp "==" (EVar "levels") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString "/"))) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest"))) (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "subs")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "walkDirSorted") (EVar "kind")) (EApp (EVar "belowLevel") (EVar "levels"))) (EVar "skip")) (EVar "full")) (EVar "subs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "inner")) () (EBlock (DoLet false false (PVar "here") (EIf (EApp (EVar "listsDirs") (EVar "kind")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString "/"))) (EVar "inner")) (EVar "inner"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "here") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))))) (EIf (EApp (EVar "listsDirs") (EVar "kind")) (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "belowLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "belowLevel" ((PVar "levels")) (EIf (EBinOp "<" (EVar "levels") (ELit (LInt 0))) (EVar "levels") (EBinOp "-" (EVar "levels") (ELit (LInt 1)))))
(DTypeSig true "walkFilesLenient" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkFilesLenient" ((PVar "root")) (EApp (EApp (EVar "walkFilesLenientSkipping") (ELam (PWild) (EVar "False"))) (EVar "root")))
(DTypeSig true "walkFilesLenientSkipping" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkFilesLenientSkipping" ((PVar "skip") (PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (ETuple (EListLit) (EListLit (EApp (EApp (EVar "namePath") (EVar "root")) (EVar "e"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "lenientDir") (EVar "skip")) (EVar "root")) (EVar "names")))))
(DData Private "LenientKind" () ((variant "LenientFile" (ConPos)) (variant "LenientDir" (ConPos)) (variant "LenientBad" (ConPos (TyCon "String"))) (variant "LenientSkip" (ConPos))) ())
(DTypeAlias false "LenientEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyCon "LenientKind")))
(DTypeSig false "lenientKind" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "LenientKind"))))
(DFunDef false "lenientKind" ((PVar "full")) (EMatch (EApp (EVar "isSymlink") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "LenientBad") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "linked")) () (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "LenientBad") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isFile") (EVar "LenientFile") (EIf (EBinOp "&&" (EFieldAccess (EVar "st") "isDir") (EApp (EVar "not") (EVar "linked"))) (EVar "LenientDir") (EVar "LenientSkip"))))))))
(DTypeSig false "lenientCollect" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "LenientEntry")))))))
(DFunDef false "lenientCollect" ((PVar "skip") (PVar "root") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "lenientKind") (EVar "full")) (arm (PCon "LenientSkip") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "LenientDir") () (EIf (EApp (EVar "skip") (EVar "full")) (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EVar "LenientDir")) (EApp (EVar "go") (EVar "rest"))))) (arm (PVar "kind") () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EVar "kind")) (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig false "lenientDir" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "lenientDir" ((PVar "skip") (PVar "root") (PVar "names")) (EApp (EApp (EVar "lenientSorted") (EVar "skip")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EApp (EApp (EApp (EVar "lenientCollect") (EVar "skip")) (EVar "root")) (EVar "names")))))
(DTypeSig false "lenientSorted" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "LenientEntry")) (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "lenientSorted" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "lenientSorted" ((PVar "skip") (PCons (PTuple PWild (PVar "full") (PVar "kind")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "files") (PVar "notes")) (EApp (EApp (EVar "lenientSorted") (EVar "skip")) (EVar "rest"))) (DoExpr (EMatch (EVar "kind") (arm (PCon "LenientFile") () (ETuple (EBinOp "::" (EVar "full") (EVar "files")) (EVar "notes"))) (arm (PCon "LenientBad" (PVar "note")) () (ETuple (EVar "files") (EBinOp "::" (EVar "note") (EVar "notes")))) (arm (PCon "LenientSkip") () (ETuple (EVar "files") (EVar "notes"))) (arm (PCon "LenientDir") () (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "files") (EBinOp "::" (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e")) (EVar "notes")))) (arm (PCon "Ok" (PVar "subs")) () (EBlock (DoLet false false (PTuple (PVar "innerFiles") (PVar "innerNotes")) (EApp (EApp (EApp (EVar "lenientDir") (EVar "skip")) (EVar "full")) (EVar "subs"))) (DoExpr (ETuple (EBinOp "++" (EVar "innerFiles") (EVar "files")) (EBinOp "++" (EVar "innerNotes") (EVar "notes"))))))))))))
(DData Public "WalkProblem" () ((variant "WalkProblem" (ConNamed (field "path" (TyCon "String")) (field "code" (TyCon "String")) (field "detail" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "WalkProblem")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "WalkProblem" ((rf "path" (PVar "$der$a0")) (rf "code" (PVar "$der$a1")) (rf "detail" (PVar "$der$a2"))) false) (PRec "WalkProblem" ((rf "path" (PVar "$der$b0")) (rf "code" (PVar "$der$b1")) (rf "detail" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "WalkProblem")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "WalkProblem" ((rf "path" (PVar "$der$a0")) (rf "code" (PVar "$der$a1")) (rf "detail" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WalkProblem {")) (ELit (LString " path = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", code = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", detail = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "walkTree" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "WalkProblem")))))))
(DFunDef false "walkTree" ((PVar "keep") (PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (ETuple (EListLit) (EListLit (EApp (EApp (EVar "walkProblem") (EVar "root")) (EVar "e"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "treeDir") (EVar "keep")) (EVar "root")) (EVar "names")))))
(DTypeSig false "walkProblem" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "WalkProblem"))))
(DFunDef false "walkProblem" ((PVar "full") (PVar "e")) (EBlock (DoLet false false (PVar "msg") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e"))) (DoExpr (EMatch (EApp (EApp (EVar "stripAfterPath") (EVar "full")) (EVar "msg")) (arm (PCon "Some" (PVar "detail")) () (ERecordCreate "WalkProblem" ((fa "path" (EVar "full")) (fa "code" (ELit (LString ""))) (fa "detail" (EVar "detail"))))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "code") (PVar "rest")) (EApp (EVar "splitCode") (EVar "msg"))) (DoExpr (ERecordCreate "WalkProblem" ((fa "path" (EVar "full")) (fa "code" (EVar "code")) (fa "detail" (EApp (EApp (EVar "optionOr") (EVar "rest")) (EApp (EApp (EVar "stripAfterPath") (EVar "full")) (EVar "rest")))))))))))))
(DTypeSig false "stripAfterPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripAfterPath" ((PVar "full") (PVar "msg")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString ": ")))) (EVar "msg")) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "Some") (EVar "rest"))) (arm (PCon "None") () (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " ")))) (EVar "msg")))))
(DTypeAlias false "TreeEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "WalkProblem")) (TyCon "FileKind"))))
(DTypeSig false "treeCollect" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "TreeEntry")))))))
(DFunDef false "treeCollect" ((PVar "keep") (PVar "root") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "name"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "keep") (EVar "full"))) (EApp (EVar "go") (EVar "rest")) (EMatch (EApp (EVar "entryKind") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EApp (EVar "Err") (EApp (EApp (EVar "walkProblem") (EVar "full")) (EVar "e")))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "Ok" (PCon "Directory")) () (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EApp (EVar "Ok") (EVar "Directory"))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "Ok" (PVar "kind")) () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EApp (EVar "Ok") (EVar "kind"))) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig false "treeDir" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "WalkProblem"))))))))
(DFunDef false "treeDir" ((PVar "keep") (PVar "root") (PVar "names")) (EApp (EApp (EVar "treeSorted") (EVar "keep")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EApp (EApp (EApp (EVar "treeCollect") (EVar "keep")) (EVar "root")) (EVar "names")))))
(DTypeSig false "treeSorted" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "TreeEntry")) (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "WalkProblem")))))))
(DFunDef false "treeSorted" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "treeSorted" ((PVar "keep") (PCons (PTuple PWild (PVar "full") (PVar "item")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "entries") (PVar "problems")) (EApp (EApp (EVar "treeSorted") (EVar "keep")) (EVar "rest"))) (DoExpr (EMatch (EVar "item") (arm (PCon "Err" (PVar "problem")) () (ETuple (EVar "entries") (EBinOp "::" (EVar "problem") (EVar "problems")))) (arm (PCon "Ok" (PCon "Directory")) () (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "Directory")) (EVar "entries")) (EBinOp "::" (EApp (EApp (EVar "walkProblem") (EVar "full")) (EVar "e")) (EVar "problems")))) (arm (PCon "Ok" (PVar "subs")) () (EBlock (DoLet false false (PTuple (PVar "innerEntries") (PVar "innerProblems")) (EApp (EApp (EApp (EVar "treeDir") (EVar "keep")) (EVar "full")) (EVar "subs"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "Directory")) (EBinOp "++" (EVar "innerEntries") (EVar "entries"))) (EBinOp "++" (EVar "innerProblems") (EVar "problems")))))))) (arm (PCon "Ok" (PVar "kind")) () (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "kind")) (EVar "entries")) (EVar "problems")))))))
(DTypeSig true "removeTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeTree" ((PVar "path")) (EMatch (EApp (EVar "treeRefusal") (EVar "path")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EINVAL: removeTree: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EVar "removeEntry") (EVar "path")))))
(DTypeSig false "treeRefusal" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "treeRefusal" ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString "the path is empty"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is not an absolute path")))) (EIf (EApp (EVar "isEmpty") (EApp (EVar "segments") (EVar "path"))) (EApp (EVar "Some") (ELit (LString "refusing the root directory"))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "part")) (EBinOp "||" (EBinOp "==" (EVar "part") (ELit (LString "."))) (EBinOp "==" (EVar "part") (ELit (LString "..")))))) (EApp (EVar "segments") (EVar "path"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " has a . or .. component")))) (EVar "None"))))))
(DTypeSig false "removeEntry" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeEntry" ((PVar "path")) (EMatch (EApp (EVar "isSymlink") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOENT"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e"))))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path")))) (arm (PCon "Ok" (PCon "False")) () (EMatch (EApp (EVar "stat") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOENT"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e"))))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EApp (EVar "removeDirTree") (EVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path")))))))))
(DTypeSig false "removeDirTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeDirTree" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "grantOwner") (EVar "path"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "listDir") (EVar "path")))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "removeEntries") (EVar "path")) (EVar "names"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "leftBehind") (EVar "path")) (EVar "names"))) (EApp (EVar "removeDir") (EVar "path"))))))))))))))
(DTypeSig false "leftBehind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "leftBehind" ((PVar "path") (PVar "names") (PVar "e")) (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "contains") (ELit (LString "�")))) (EVar "names")) (arm (PCons (PVar "name") PWild) () (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOTEMPTY"))) (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST")))) (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinPath") (EVar "path")) (EVar "name")))) (ELit (LString ": the name of this entry is not UTF-8, so no path names it and it is left in place"))) (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e")))) (arm (PList) () (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "removeEntries" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeEntry") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))))
(DTypeSig false "grantOwner" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "grantOwner" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "fileMode") (EVar "path")))) (ELam ((PVar "mode")) (EIf (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 448))) (ELit (LInt 448))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EApp (EVar "setFileMode") (EVar "path")) (EApp (EApp (EVar "bitOr") (EVar "mode")) (ELit (LInt 448)))))))))
(DTypeSig true "withTempDir" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "withTempDir" ((PVar "prefix") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "makeTempDir") (EVar "prefix"))) (ELam ((PVar "dir")) (ELet false (PVar "value") (EApp (EVar "body") (EVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeTree") (EVar "dir"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EVar "value"))))))))))
(DTypeSig true "glob" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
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
(DTypeSig false "filesOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "filesOnly" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "filesOnly" ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "isFile") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "p")) (EVar "e")))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "p") (EVar "$sec$s")))) (EApp (EVar "filesOnly") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "filesOnly") (EVar "rest")))))
(DTypeSig true "fixtureFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureFiles" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "walkDir") (EVar "root"))) (ELam ((PVar "paths")) (EApp (EApp (EVar "nonEmptyFiles") (EVar "root")) (EVar "paths")))))
(DTypeSig false "nonEmptyFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nonEmptyFiles" ((PVar "root") (PVar "paths")) (EMatch (EApp (EVar "filesOnly") (EVar "paths")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture files found"))))) (arm (PCon "Ok" (PVar "fs")) () (EApp (EVar "Ok") (EVar "fs")))))
(DTypeSig true "fixtureFilesIn" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureFilesIn" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "root"))) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "names")) (EApp (EApp (EVar "nonEmptyFiles") (EVar "root")) (EApp (EVar "sort") (EApp (EApp (EVar "map") (EApp (EVar "joinPath") (EVar "root"))) (EVar "names")))))))
(DTypeSig false "dirsOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dirsOnly" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "dirsOnly" ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "isDir") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "p") (EVar "$sec$s")))) (EApp (EVar "dirsOnly") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "dirsOnly") (EVar "rest")))))
(DTypeSig true "fixtureDirs" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureDirs" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "root"))) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "names")) (EMatch (EApp (EVar "dirsOnly") (EApp (EApp (EVar "map") (EApp (EVar "joinPath") (EVar "root"))) (EVar "names"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture directories found"))))) (arm (PCon "Ok" (PVar "ds")) () (EApp (EVar "Ok") (EVar "ds")))))))
(DTypeSig true "expectUnitCount" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "expectUnitCount" ((PVar "want") (PVar "units")) (EBlock (DoLet false false (PVar "got") (EApp (EVar "length") (EVar "units"))) (DoExpr (EIf (EBinOp "==" (EVar "got") (EVar "want")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "want")))) (ELit (LString " units, found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "got")))) (ELit (LString ""))))))))
(DProp false "Eq FileStat is reflexive and field-discriminating" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "base") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "base") (EVar "base")) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "size" (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "isDir" (EApp (EVar "not") (EVar "b")))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "isFile" (EVar "b"))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "mtime" (EBinOp "+" (EApp (EVar "intToFloat") (EVar "n")) (ELit (LFloat 1.0))))))) (EVar "False"))))))
(DProp false "Debug FileStat separates records that Eq separates" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "x") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n")))))) (DoLet false false (PVar "y") (EVariantUpdate "FileStat" (EVar "x") ((fa "size" (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "debug") (EVar "x")) (EApp (EVar "debug") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n"))))))) (EBinOp "==" (EBinOp "==" (EApp (EVar "debug") (EVar "x")) (EApp (EVar "debug") (EVar "y"))) (EVar "False"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Result" true))))
(DUse false (UseGroup ("file_mode") ((mem "ownerOnlyMode" false))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseGroup ("path") ((mem "basename" false) (mem "dirname" false) (mem "joinPath" false) (mem "matchGlob" false) (mem "segments" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "drop" false) (mem "endsWith" false) (mem "indexOf" false) (mem "isDigit" false) (mem "isUpperAscii" false) (mem "lastIndexOf" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "take" false) (mem "toChars" false))))
(DData Public "FileStat" () ((variant "FileStat" (ConNamed (field "size" (TyCon "Int")) (field "isDir" (TyCon "Bool")) (field "isFile" (TyCon "Bool")) (field "mtime" (TyCon "Float"))))) ())
(DImpl true "Eq" ((TyCon "FileStat")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "FileStat" ((rf "size" (PVar "$der$a0")) (rf "isDir" (PVar "$der$a1")) (rf "isFile" (PVar "$der$a2")) (rf "mtime" (PVar "$der$a3"))) false) (PRec "FileStat" ((rf "size" (PVar "$der$b0")) (rf "isDir" (PVar "$der$b1")) (rf "isFile" (PVar "$der$b2")) (rf "mtime" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "FileStat")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "FileStat" ((rf "size" (PVar "$der$a0")) (rf "isDir" (PVar "$der$a1")) (rf "isFile" (PVar "$der$a2")) (rf "mtime" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "FileStat {")) (ELit (LString " size = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", isDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", isFile = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mtime = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "stat" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FileStat")))))
(DFunDef false "stat" ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "sz") (PVar "d") (PVar "f") (PVar "m"))) (ERecordCreate "FileStat" ((fa "size" (EVar "sz")) (fa "isDir" (EVar "d")) (fa "isFile" (EVar "f")) (fa "mtime" (EVar "m")))))) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "p"))) (EApp (EVar "statFile") (EVar "p")))))
(DTypeSig true "isDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "isDir" ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "isDir"))) (EApp (EVar "stat") (EVar "p"))))
(DTypeSig true "isFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "isFile" ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "isFile"))) (EApp (EVar "stat") (EVar "p"))))
(DTypeSig true "fileSize" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "fileSize" ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "st")) (EFieldAccess (EVar "st") "size"))) (EApp (EVar "stat") (EVar "p"))))
(DData Public "FileKind" () ((variant "RegularFile" (ConPos)) (variant "Directory" (ConPos)) (variant "SymbolicLink" (ConPos)) (variant "SpecialFile" (ConPos))) ())
(DImpl true "Eq" ((TyCon "FileKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RegularFile") (PCon "RegularFile")) () (EVar "True")) (arm (PTuple (PCon "Directory") (PCon "Directory")) () (EVar "True")) (arm (PTuple (PCon "SymbolicLink") (PCon "SymbolicLink")) () (EVar "True")) (arm (PTuple (PCon "SpecialFile") (PCon "SpecialFile")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FileKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RegularFile") () (ELit (LString "RegularFile"))) (arm (PCon "Directory") () (ELit (LString "Directory"))) (arm (PCon "SymbolicLink") () (ELit (LString "SymbolicLink"))) (arm (PCon "SpecialFile") () (ELit (LString "SpecialFile")))))))
(DTypeSig true "entryKind" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FileKind")))))
(DFunDef false "entryKind" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "isSymlink") (EVar "path")))) (ELam ((PVar "link")) (EIf (EVar "link") (EApp (EVar "Ok") (EVar "SymbolicLink")) (EApp (EApp (EMethodRef "map") (EVar "kindOfStat")) (EApp (EVar "stat") (EVar "path")))))))
(DTypeSig false "kindOfStat" (TyFun (TyCon "FileStat") (TyCon "FileKind")))
(DFunDef false "kindOfStat" ((PVar "st")) (EIf (EFieldAccess (EVar "st") "isDir") (EVar "Directory") (EIf (EFieldAccess (EVar "st") "isFile") (EVar "RegularFile") (EIf (EVar "otherwise") (EVar "SpecialFile") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "findProgram" (TyFun (TyCon "String") (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProgram" ((PVar "name")) (EIf (EBinOp "==" (EVar "name") (ELit (LString ""))) (EVar "None") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "name")) (EIf (EApp (EVar "isProgramFile") (EVar "name")) (EApp (EVar "Some") (EVar "name")) (EVar "None")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "/"))) (EVar "name")) (EApp (EApp (EVar "programIn") (ELit (LString "."))) (EVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "getEnv") (ELit (LString "PATH")))) (ELam ((PVar "searchPath")) (EApp (EApp (EVar "firstProgram") (EVar "name")) (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "searchPath")))))))))
(DTypeSig false "isProgramFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Bool"))))
(DFunDef false "isProgramFile" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "True") PWild)) () (EMatch (EApp (EVar "fileMode") (EVar "path")) (arm (PCon "Ok" (PVar "mode")) () (EBinOp "/=" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 73))) (ELit (LInt 0)))) (arm (PCon "Err" PWild) () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "firstProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstProgram" (PWild (PList)) (EVar "None"))
(DFunDef false "firstProgram" ((PVar "name") (PCons (PVar "dir") (PVar "rest"))) (EMatch (EApp (EApp (EVar "programIn") (EVar "dir")) (EVar "name")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EVar "firstProgram") (EVar "name")) (EVar "rest")))))
(DTypeSig false "programIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Env" "FileRead") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "programIn" ((PVar "dir") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "absoluteDir") (EVar "dir"))) (ELam ((PVar "base")) (ELet false (PVar "candidate") (EApp (EApp (EVar "joinPath") (EVar "base")) (EVar "name")) (EIf (EApp (EVar "isProgramFile") (EVar "candidate")) (EApp (EVar "Some") (EVar "candidate")) (EVar "None"))))))
(DTypeSig false "absoluteDir" (TyFun (TyCon "String") (TyEffect ("Env") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "absoluteDir" ((PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "dir")) (EApp (EVar "Some") (EVar "dir")) (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "here")) () (EApp (EVar "Some") (EIf (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EVar "here") (EApp (EApp (EVar "joinPath") (EVar "here")) (EVar "dir"))))))))
(DTypeSig true "createNew" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "createNew" ((PVar "path")) (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "False")))
(DTypeSig true "copyFile" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileRead" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "copyFile" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "copyFileRaw") (EVar "src")) (EVar "dst")))
(DTypeSig true "editFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyEffect ((atom "FileRead" (name "path")) (atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "editFile" ((PVar "path") (PVar "f")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EVar "f") (EVar "text")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath0") (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "t")) () (EIf (EBinOp "==" (EVar "t") (EVar "text")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "t")))))))))
(DTypeSig true "copyTree" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "copyTree" ((PVar "src") (PVar "dst")) (EIf (EBinOp "||" (EBinOp "==" (EVar "src") (ELit (LString ""))) (EBinOp "==" (EVar "dst") (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "ENOENT: copyTree: empty path"))) (EIf (EBinOp "||" (EApp (EVar "fileExists") (EVar "dst")) (EApp (EVar "listedInParent") (EVar "dst"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": already exists")))) (EMatch (EApp (EVar "stat") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "src")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EApp (EVar "not") (EFieldAccess (EVar "st") "isDir")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EVar "src"))) (ELit (LString ": not a directory")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EVar "FilesAndDirs")) (EUnOp "-" (ELit (LInt 1)))) (ELam (PWild) (EVar "False"))) (EVar "src"))) (ELam ((PVar "dirs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "walkFiles") (EVar "src"))) (ELam ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "dst"))) (EApp (EVar "mkdirAll") (EVar "dst")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "copyEntries") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "src")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "src"))))) (ELit (LString "/")))) (EVar "dst")) (EBinOp "++" (EVar "dirs") (EVar "files")))))))))))))))))
(DTypeSig false "listedInParent" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Bool"))))
(DFunDef false "listedInParent" ((PVar "path")) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "withoutTrailingSlashes") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "listDir") (EApp (EVar "dirname") (EVar "bare"))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EDictApp "elem") (EApp (EVar "basename") (EVar "bare"))) (EVar "names"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DTypeSig false "withoutTrailingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutTrailingSlashes" ((PVar "path")) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")) (arm (PCon "Some" (PVar "shorter")) () (EApp (EVar "withoutTrailingSlashes") (EVar "shorter"))) (arm (PCon "None") () (EVar "path"))))
(DTypeSig false "copyEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "copyEntries" ((PVar "prefix") (PVar "dst") (PVar "entries0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "entry") (PVar "rest"))) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "optionOr") (EVar "entry")) (EApp (EApp (EVar "stripPrefix") (EVar "prefix")) (EVar "entry")))) (DoExpr (EMatch (EApp (EApp (EVar "copyEntry") (EVar "entry")) (EApp (EApp (EVar "joinPath") (EVar "dst")) (EVar "rel"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "entries0"))))
(DTypeSig false "copyEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "copyEntry" ((PVar "from") (PVar "to")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "from")) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "optionOr") (EVar "to")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "to")))) (DoExpr (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "dir"))) (EApp (EVar "makeDir") (EVar "dir"))))) (EApp (EApp (EVar "copyFile") (EVar "from")) (EVar "to"))))
(DTypeSig true "errCode" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "errCode" ((PVar "e")) (EMatch (EApp (EVar "splitCode") (EVar "e")) (arm (PTuple (PVar "code") PWild) () (EVar "code"))))
(DTypeSig false "splitCode" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "splitCode" ((PVar "e")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString ": "))) (EVar "e")) (arm (PCon "None") () (ETuple (ELit (LString "")) (EVar "e"))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EVar "take") (EVar "i")) (EVar "e"))) (DoExpr (EIf (EApp (EVar "isCodeToken") (EVar "token")) (ETuple (EVar "token") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "e"))) (ETuple (ELit (LString "")) (EVar "e"))))))))
(DTypeSig false "isCodeToken" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCodeToken" ((PVar "token")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "E"))) (EVar "token")) (arm (PCon "Some" (PVar "rest")) () (EBinOp "&&" (EBinOp "/=" (EVar "rest") (ELit (LString ""))) (EApp (EApp (EDictApp "all") (EVar "isCodeChar")) (EApp (EVar "toChars") (EVar "rest"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isCodeChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCodeChar" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isUpperAscii") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DTypeSig false "namePath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namePath" ((PVar "path") (PVar "e")) (EMatch (EApp (EVar "splitCode") (EVar "e")) (arm (PTuple (PLit (LString "")) PWild) () (EApp (EApp (EVar "namePath0") (EVar "path")) (EVar "e"))) (arm (PTuple (PVar "code") (PVar "rest")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "namePath0") (EVar "path")) (EVar "rest")))) (ELit (LString ""))))))
(DTypeSig false "entryError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryError" ((PVar "full") (PVar "e")) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "�"))) (EVar "full")) (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOENT")))) (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString ": the name of this entry is not UTF-8, so no path names it"))) (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e"))))
(DTypeSig false "namePath0" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namePath0" ((PVar "path") (PVar "e")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": ")))) (EVar "e")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " ")))) (EVar "e"))) (EVar "e") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))
(DTypeSig true "replaceDurably" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceDurably" ((PVar "staged") (PVar "target") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "staged"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EApp (EVar "keptMode") (EVar "target"))) (EVar "content")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "commitStaged") (EVar "staged")) (EVar "target")))))))
(DTypeSig true "replaceDurablyBytes" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceDurablyBytes" ((PVar "staged") (PVar "target") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "staged"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EApp (EVar "keptMode") (EVar "target"))) (ELit (LString ""))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "staged"))) (EApp (EApp (EVar "writeFileBytes") (EVar "staged")) (EVar "content")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "commitStaged") (EVar "staged")) (EVar "target")))))))))))
(DTypeSig false "commitStaged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "commitStaged" ((PVar "staged") (PVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "staged"))) (EApp (EVar "fsync") (EVar "staged")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "renameError") (EVar "staged")) (EVar "target"))) (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "target")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (ELet false (PVar "dir") (EApp (EVar "dirname") (EVar "target")) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "dir"))) (EApp (EVar "fsync") (EVar "dir")))))))))))))
(DTypeSig false "renameError" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "renameError" ((PVar "staged") (PVar "target") (PVar "e")) (EApp (EApp (EVar "namePath") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "staged"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "")))) (EApp (EVar "unnamed") (EVar "e"))))
(DTypeSig false "unnamed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unnamed" ((PVar "e")) (EBlock (DoLet false false (PTuple (PVar "code") (PVar "rest")) (EApp (EVar "splitCode") (EVar "e"))) (DoLet false false (PVar "text") (EApp (EVar "textAfterLastColon") (EVar "rest"))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LString ""))) (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))))
(DTypeSig false "textAfterLastColon" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "textAfterLastColon" ((PVar "rest")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString ": "))) (EVar "rest")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "rest"))) (arm (PCon "None") () (EVar "rest"))))
(DTypeSig false "keptMode" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Int"))))
(DFunDef false "keptMode" ((PVar "target")) (EMatch (EApp (EVar "fileMode") (EVar "target")) (arm (PCon "Ok" (PVar "mode")) () (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 511)))) (arm (PCon "Err" PWild) () (EVar "ownerOnlyMode"))))
(DTypeSig true "mkdirAll" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "mkdirAll" ((PVar "path")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EApp (EApp (EVar "namePath") (EVar "path")) (EApp (EVar "unnamed") (EVar "e"))))) (EApp (EVar "makeDirs") (EVar "path"))))
(DTypeSig false "makeDirs" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "makeDirs" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EBinOp "==" (EVar "path") (ELit (LString ".")))) (EBinOp "==" (EVar "path") (ELit (LString "/")))) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "makeDir") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EMatch (EApp (EVar "errCode") (EVar "e")) (arm (PLit (LString "EEXIST")) () (EApp (EApp (EVar "existingDir") (EVar "path")) (EVar "e"))) (arm (PLit (LString "ENOENT")) () (EMatch (EApp (EVar "makeDirs") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EVar "makeDir") (EVar "path")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e2")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e2")) (ELit (LString "EEXIST"))) (EApp (EApp (EVar "existingDir") (EVar "path")) (EVar "e2")) (EApp (EVar "Err") (EVar "e2")))))) (arm (PCon "Err" (PVar "pe")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "pe")) (ELit (LString "EEXIST"))) (EApp (EVar "Err") (EVar "e")) (EApp (EVar "Err") (EVar "pe")))))) (arm PWild () (EApp (EVar "Err") (EVar "e"))))))))
(DTypeSig false "existingDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "existingDir" ((PVar "path") (PVar "e")) (EMatch (EApp (EVar "isDir") (EVar "path")) (arm (PCon "Ok" (PCon "True")) () (EApp (EVar "Ok") (ELit LUnit))) (arm PWild () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig true "mkdirAllDurably" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "mkdirAllDurably" ((PVar "path")) (EMatch (EApp (EVar "durableWalk") (EVar "path")) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PCon "Unmade" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Err" (PCon "Unflushed" (PVar "e"))) () (EApp (EVar "Err") (EVar "e")))))
(DData Private "DurableErr" () ((variant "Unmade" (ConPos (TyCon "String"))) (variant "Unflushed" (ConPos (TyCon "String")))) ())
(DTypeSig false "durableWalk" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "DurableErr")) (TyCon "Unit")))))
(DFunDef false "durableWalk" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString ""))) (EBinOp "==" (EVar "path") (ELit (LString ".")))) (EBinOp "==" (EVar "path") (ELit (LString "/")))) (EBinOp "==" (EApp (EVar "isDir") (EVar "path")) (EApp (EVar "Ok") (EVar "True")))) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "durableWalk") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "mkdirAll") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EMatch (EApp (EVar "fsync") (EApp (EVar "dirname") (EVar "path"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unflushed") (EApp (EApp (EVar "namePath") (EApp (EVar "dirname") (EVar "path"))) (EVar "e"))))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Ok") (ELit LUnit))))))) (arm (PCon "Err" (PCon "Unflushed" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "Unflushed") (EVar "e")))) (arm (PCon "Err" (PCon "Unmade" (PVar "pe"))) () (EMatch (EApp (EVar "mkdirAll") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "e")))) (arm (PCon "Ok" (PLit LUnit)) () (EApp (EVar "Err") (EApp (EVar "Unmade") (EVar "pe")))))))))
(DTypeSig true "walkDir" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkDir" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "root"))) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "entries")) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "entries")))))
(DTypeSig false "walkEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkEntries" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "walkEntries" ((PVar "root") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "subs")) () (EMatch (EApp (EApp (EVar "walkEntries") (EVar "full")) (EVar "subs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "inner")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "after")) (EBinOp "::" (EVar "full") (EBinOp "++" (EVar "inner") (EVar "after"))))) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "rest"))))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EApp (EVar "walkEntries") (EVar "root")) (EVar "rest")))))))))
(DTypeSig true "walkFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkFiles" ((PVar "root")) (EApp (EApp (EVar "walkFilesSkipping") (ELam (PWild) (EVar "False"))) (EVar "root")))
(DTypeSig true "walkFilesSkipping" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkFilesSkipping" ((PVar "skip") (PVar "root")) (EApp (EApp (EApp (EApp (EVar "walkFilesTo") (EVar "FilesOnly")) (EUnOp "-" (ELit (LInt 1)))) (EVar "skip")) (EVar "root")))
(DData Private "WalkKind" () ((variant "FilesOnly" (ConPos)) (variant "FilesAndDirs" (ConPos))) ())
(DTypeSig false "listsDirs" (TyFun (TyCon "WalkKind") (TyCon "Bool")))
(DFunDef false "listsDirs" ((PCon "FilesOnly")) (EVar "False"))
(DFunDef false "listsDirs" ((PCon "FilesAndDirs")) (EVar "True"))
(DTypeSig false "walkFilesTo" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "walkFilesTo" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "root")) (EVar "e")))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EApp (EApp (EVar "walkDirSorted") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EVar "root")) (EVar "names")))))
(DTypeAlias false "WalkEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyCon "Bool")))
(DTypeSig false "collectEntries" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "WalkEntry"))))))))))
(DFunDef false "collectEntries" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root") (PVar "names0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EIf (EBinOp "||" (EApp (EVar "skip") (EVar "full")) (EBinOp "&&" (EBinOp "==" (EVar "levels") (ELit (LInt 1))) (EApp (EVar "not") (EApp (EVar "listsDirs") (EVar "kind"))))) (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EVar "True")) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))) (EIf (EFieldAccess (EVar "st") "isFile") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EVar "False")) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "names0"))))
(DTypeSig false "walkDirSorted" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "walkDirSorted" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "root") (PVar "names")) (EBlock (DoLet false false (PVar "collected") (EApp (EApp (EApp (EApp (EApp (EVar "collectEntries") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EVar "root")) (EVar "names"))) (DoExpr (EMatch (EVar "collected") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EVar "walkSorted") (EVar "kind")) (EVar "levels")) (EVar "skip")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EVar "entries"))))))))
(DTypeSig false "walkSorted" (TyFun (TyCon "WalkKind") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "WalkEntry")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "walkSorted" ((PVar "kind") (PVar "levels") (PVar "skip") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PCons (PTuple PWild (PVar "full") (PVar "isDirectory")) (PVar "rest"))) (EIf (EVar "isDirectory") (EIf (EBinOp "&&" (EApp (EVar "listsDirs") (EVar "kind")) (EBinOp "==" (EVar "levels") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString "/"))) (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest"))) (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "subs")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "walkDirSorted") (EVar "kind")) (EApp (EVar "belowLevel") (EVar "levels"))) (EVar "skip")) (EVar "full")) (EVar "subs")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "inner")) () (EBlock (DoLet false false (PVar "here") (EIf (EApp (EVar "listsDirs") (EVar "kind")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString "/"))) (EVar "inner")) (EVar "inner"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "here") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))))) (EIf (EApp (EVar "listsDirs") (EVar "kind")) (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "belowLevel" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "belowLevel" ((PVar "levels")) (EIf (EBinOp "<" (EVar "levels") (ELit (LInt 0))) (EVar "levels") (EBinOp "-" (EVar "levels") (ELit (LInt 1)))))
(DTypeSig true "walkFilesLenient" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "walkFilesLenient" ((PVar "root")) (EApp (EApp (EVar "walkFilesLenientSkipping") (ELam (PWild) (EVar "False"))) (EVar "root")))
(DTypeSig true "walkFilesLenientSkipping" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "walkFilesLenientSkipping" ((PVar "skip") (PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (ETuple (EListLit) (EListLit (EApp (EApp (EVar "namePath") (EVar "root")) (EVar "e"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "lenientDir") (EVar "skip")) (EVar "root")) (EVar "names")))))
(DData Private "LenientKind" () ((variant "LenientFile" (ConPos)) (variant "LenientDir" (ConPos)) (variant "LenientBad" (ConPos (TyCon "String"))) (variant "LenientSkip" (ConPos))) ())
(DTypeAlias false "LenientEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyCon "LenientKind")))
(DTypeSig false "lenientKind" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "LenientKind"))))
(DFunDef false "lenientKind" ((PVar "full")) (EMatch (EApp (EVar "isSymlink") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "LenientBad") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "linked")) () (EMatch (EApp (EVar "stat") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "LenientBad") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e")))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isFile") (EVar "LenientFile") (EIf (EBinOp "&&" (EFieldAccess (EVar "st") "isDir") (EApp (EVar "not") (EVar "linked"))) (EVar "LenientDir") (EVar "LenientSkip"))))))))
(DTypeSig false "lenientCollect" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "LenientEntry")))))))
(DFunDef false "lenientCollect" ((PVar "skip") (PVar "root") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "lenientKind") (EVar "full")) (arm (PCon "LenientSkip") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "LenientDir") () (EIf (EApp (EVar "skip") (EVar "full")) (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EVar "LenientDir")) (EApp (EVar "go") (EVar "rest"))))) (arm (PVar "kind") () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EVar "kind")) (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig false "lenientDir" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "lenientDir" ((PVar "skip") (PVar "root") (PVar "names")) (EApp (EApp (EVar "lenientSorted") (EVar "skip")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EApp (EApp (EApp (EVar "lenientCollect") (EVar "skip")) (EVar "root")) (EVar "names")))))
(DTypeSig false "lenientSorted" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "LenientEntry")) (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "lenientSorted" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "lenientSorted" ((PVar "skip") (PCons (PTuple PWild (PVar "full") (PVar "kind")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "files") (PVar "notes")) (EApp (EApp (EVar "lenientSorted") (EVar "skip")) (EVar "rest"))) (DoExpr (EMatch (EVar "kind") (arm (PCon "LenientFile") () (ETuple (EBinOp "::" (EVar "full") (EVar "files")) (EVar "notes"))) (arm (PCon "LenientBad" (PVar "note")) () (ETuple (EVar "files") (EBinOp "::" (EVar "note") (EVar "notes")))) (arm (PCon "LenientSkip") () (ETuple (EVar "files") (EVar "notes"))) (arm (PCon "LenientDir") () (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (ETuple (EVar "files") (EBinOp "::" (EApp (EApp (EVar "namePath") (EVar "full")) (EVar "e")) (EVar "notes")))) (arm (PCon "Ok" (PVar "subs")) () (EBlock (DoLet false false (PTuple (PVar "innerFiles") (PVar "innerNotes")) (EApp (EApp (EApp (EVar "lenientDir") (EVar "skip")) (EVar "full")) (EVar "subs"))) (DoExpr (ETuple (EBinOp "++" (EVar "innerFiles") (EVar "files")) (EBinOp "++" (EVar "innerNotes") (EVar "notes"))))))))))))
(DData Public "WalkProblem" () ((variant "WalkProblem" (ConNamed (field "path" (TyCon "String")) (field "code" (TyCon "String")) (field "detail" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "WalkProblem")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "WalkProblem" ((rf "path" (PVar "$der$a0")) (rf "code" (PVar "$der$a1")) (rf "detail" (PVar "$der$a2"))) false) (PRec "WalkProblem" ((rf "path" (PVar "$der$b0")) (rf "code" (PVar "$der$b1")) (rf "detail" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "WalkProblem")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "WalkProblem" ((rf "path" (PVar "$der$a0")) (rf "code" (PVar "$der$a1")) (rf "detail" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WalkProblem {")) (ELit (LString " path = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", code = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", detail = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "walkTree" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "WalkProblem")))))))
(DFunDef false "walkTree" ((PVar "keep") (PVar "root")) (EMatch (EApp (EVar "listDir") (EVar "root")) (arm (PCon "Err" (PVar "e")) () (ETuple (EListLit) (EListLit (EApp (EApp (EVar "walkProblem") (EVar "root")) (EVar "e"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EApp (EVar "treeDir") (EVar "keep")) (EVar "root")) (EVar "names")))))
(DTypeSig false "walkProblem" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "WalkProblem"))))
(DFunDef false "walkProblem" ((PVar "full") (PVar "e")) (EBlock (DoLet false false (PVar "msg") (EApp (EApp (EVar "entryError") (EVar "full")) (EVar "e"))) (DoExpr (EMatch (EApp (EApp (EVar "stripAfterPath") (EVar "full")) (EVar "msg")) (arm (PCon "Some" (PVar "detail")) () (ERecordCreate "WalkProblem" ((fa "path" (EVar "full")) (fa "code" (ELit (LString ""))) (fa "detail" (EVar "detail"))))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "code") (PVar "rest")) (EApp (EVar "splitCode") (EVar "msg"))) (DoExpr (ERecordCreate "WalkProblem" ((fa "path" (EVar "full")) (fa "code" (EVar "code")) (fa "detail" (EApp (EApp (EVar "optionOr") (EVar "rest")) (EApp (EApp (EVar "stripAfterPath") (EVar "full")) (EVar "rest")))))))))))))
(DTypeSig false "stripAfterPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripAfterPath" ((PVar "full") (PVar "msg")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString ": ")))) (EVar "msg")) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "Some") (EVar "rest"))) (arm (PCon "None") () (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "full"))) (ELit (LString " ")))) (EVar "msg")))))
(DTypeAlias false "TreeEntry" () (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "WalkProblem")) (TyCon "FileKind"))))
(DTypeSig false "treeCollect" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "TreeEntry")))))))
(DFunDef false "treeCollect" ((PVar "keep") (PVar "root") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "name"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "keep") (EVar "full"))) (EApp (EVar "go") (EVar "rest")) (EMatch (EApp (EVar "entryKind") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EApp (EVar "Err") (EApp (EApp (EVar "walkProblem") (EVar "full")) (EVar "e")))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "Ok" (PCon "Directory")) () (EBinOp "::" (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "/"))) (EVar "full") (EApp (EVar "Ok") (EVar "Directory"))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "Ok" (PVar "kind")) () (EBinOp "::" (ETuple (EVar "name") (EVar "full") (EApp (EVar "Ok") (EVar "kind"))) (EApp (EVar "go") (EVar "rest"))))))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig false "treeDir" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "WalkProblem"))))))))
(DFunDef false "treeDir" ((PVar "keep") (PVar "root") (PVar "names")) (EApp (EApp (EVar "treeSorted") (EVar "keep")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "key") PWild PWild)) (EVar "key"))) (EApp (EApp (EApp (EVar "treeCollect") (EVar "keep")) (EVar "root")) (EVar "names")))))
(DTypeSig false "treeSorted" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "TreeEntry")) (TyEffect ("FileRead") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "FileKind"))) (TyApp (TyCon "List") (TyCon "WalkProblem")))))))
(DFunDef false "treeSorted" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "treeSorted" ((PVar "keep") (PCons (PTuple PWild (PVar "full") (PVar "item")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "entries") (PVar "problems")) (EApp (EApp (EVar "treeSorted") (EVar "keep")) (EVar "rest"))) (DoExpr (EMatch (EVar "item") (arm (PCon "Err" (PVar "problem")) () (ETuple (EVar "entries") (EBinOp "::" (EVar "problem") (EVar "problems")))) (arm (PCon "Ok" (PCon "Directory")) () (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Err" (PVar "e")) () (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "Directory")) (EVar "entries")) (EBinOp "::" (EApp (EApp (EVar "walkProblem") (EVar "full")) (EVar "e")) (EVar "problems")))) (arm (PCon "Ok" (PVar "subs")) () (EBlock (DoLet false false (PTuple (PVar "innerEntries") (PVar "innerProblems")) (EApp (EApp (EApp (EVar "treeDir") (EVar "keep")) (EVar "full")) (EVar "subs"))) (DoExpr (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "Directory")) (EBinOp "++" (EVar "innerEntries") (EVar "entries"))) (EBinOp "++" (EVar "innerProblems") (EVar "problems")))))))) (arm (PCon "Ok" (PVar "kind")) () (ETuple (EBinOp "::" (ETuple (EVar "full") (EVar "kind")) (EVar "entries")) (EVar "problems")))))))
(DTypeSig true "removeTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeTree" ((PVar "path")) (EMatch (EApp (EVar "treeRefusal") (EVar "path")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EINVAL: removeTree: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EVar "removeEntry") (EVar "path")))))
(DTypeSig false "treeRefusal" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "treeRefusal" ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EApp (EVar "Some") (ELit (LString "the path is empty"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is not an absolute path")))) (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "segments") (EVar "path"))) (EApp (EVar "Some") (ELit (LString "refusing the root directory"))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "part")) (EBinOp "||" (EBinOp "==" (EVar "part") (ELit (LString "."))) (EBinOp "==" (EVar "part") (ELit (LString "..")))))) (EApp (EVar "segments") (EVar "path"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " has a . or .. component")))) (EVar "None"))))))
(DTypeSig false "removeEntry" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeEntry" ((PVar "path")) (EMatch (EApp (EVar "isSymlink") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOENT"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e"))))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path")))) (arm (PCon "Ok" (PCon "False")) () (EMatch (EApp (EVar "stat") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOENT"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e"))))) (arm (PCon "Ok" (PVar "st")) () (EIf (EFieldAccess (EVar "st") "isDir") (EApp (EVar "removeDirTree") (EVar "path")) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path")))))))))
(DTypeSig false "removeDirTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeDirTree" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "grantOwner") (EVar "path"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "listDir") (EVar "path")))) (ELam ((PVar "names")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "removeEntries") (EVar "path")) (EVar "names"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "leftBehind") (EVar "path")) (EVar "names"))) (EApp (EVar "removeDir") (EVar "path"))))))))))))))
(DTypeSig false "leftBehind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "leftBehind" ((PVar "path") (PVar "names") (PVar "e")) (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EVar "contains") (ELit (LString "�")))) (EVar "names")) (arm (PCons (PVar "name") PWild) () (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "ENOTEMPTY"))) (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST")))) (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinPath") (EVar "path")) (EVar "name")))) (ELit (LString ": the name of this entry is not UTF-8, so no path names it and it is left in place"))) (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e")))) (arm (PList) () (EApp (EApp (EVar "namePath") (EVar "path")) (EVar "e")))))
(DTypeSig false "removeEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "removeEntries" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "removeEntries" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeEntry") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "name")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "removeEntries") (EVar "dir")) (EVar "rest")))))))
(DTypeSig false "grantOwner" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "grantOwner" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EVar "fileMode") (EVar "path")))) (ELam ((PVar "mode")) (EIf (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 448))) (ELit (LInt 448))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "path"))) (EApp (EApp (EVar "setFileMode") (EVar "path")) (EApp (EApp (EVar "bitOr") (EVar "mode")) (ELit (LInt 448)))))))))
(DTypeSig true "withTempDir" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "withTempDir" ((PVar "prefix") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "makeTempDir") (EVar "prefix"))) (ELam ((PVar "dir")) (ELet false (PVar "value") (EApp (EVar "body") (EVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "removeTree") (EVar "dir"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EVar "value"))))))))))
(DTypeSig true "glob" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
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
(DTypeSig false "filesOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "filesOnly" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "filesOnly" ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "isFile") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EApp (EVar "namePath") (EVar "p")) (EVar "e")))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "p") (EVar "$sec$s")))) (EApp (EVar "filesOnly") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "filesOnly") (EVar "rest")))))
(DTypeSig true "fixtureFiles" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureFiles" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "walkDir") (EVar "root"))) (ELam ((PVar "paths")) (EApp (EApp (EVar "nonEmptyFiles") (EVar "root")) (EVar "paths")))))
(DTypeSig false "nonEmptyFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nonEmptyFiles" ((PVar "root") (PVar "paths")) (EMatch (EApp (EVar "filesOnly") (EVar "paths")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture files found"))))) (arm (PCon "Ok" (PVar "fs")) () (EApp (EVar "Ok") (EVar "fs")))))
(DTypeSig true "fixtureFilesIn" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureFilesIn" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "root"))) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "names")) (EApp (EApp (EVar "nonEmptyFiles") (EVar "root")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EApp (EVar "joinPath") (EVar "root"))) (EVar "names")))))))
(DTypeSig false "dirsOnly" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dirsOnly" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "dirsOnly" ((PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "isDir") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "p") (EVar "$sec$s")))) (EApp (EVar "dirsOnly") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "dirsOnly") (EVar "rest")))))
(DTypeSig true "fixtureDirs" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fixtureDirs" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "namePath") (EVar "root"))) (EApp (EVar "listDir") (EVar "root")))) (ELam ((PVar "names")) (EMatch (EApp (EVar "dirsOnly") (EApp (EApp (EMethodRef "map") (EApp (EVar "joinPath") (EVar "root"))) (EVar "names"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture directories found"))))) (arm (PCon "Ok" (PVar "ds")) () (EApp (EVar "Ok") (EVar "ds")))))))
(DTypeSig true "expectUnitCount" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "expectUnitCount" ((PVar "want") (PVar "units")) (EBlock (DoLet false false (PVar "got") (EApp (EMethodRef "length") (EVar "units"))) (DoExpr (EIf (EBinOp "==" (EVar "got") (EVar "want")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "want")))) (ELit (LString " units, found "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "got")))) (ELit (LString ""))))))))
(DProp false "Eq FileStat is reflexive and field-discriminating" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "base") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "base") (EVar "base")) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "size" (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "isDir" (EApp (EVar "not") (EVar "b")))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "isFile" (EVar "b"))))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EVar "base") (EVariantUpdate "FileStat" (EVar "base") ((fa "mtime" (EBinOp "+" (EApp (EVar "intToFloat") (EVar "n")) (ELit (LFloat 1.0))))))) (EVar "False"))))))
(DProp false "Debug FileStat separates records that Eq separates" ((pp "n" (TyCon "Int")) (pp "b" (TyCon "Bool"))) (EBlock (DoLet false false (PVar "x") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n")))))) (DoLet false false (PVar "y") (EVariantUpdate "FileStat" (EVar "x") ((fa "size" (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "debug") (EVar "x")) (EApp (EMethodRef "debug") (ERecordCreate "FileStat" ((fa "size" (EVar "n")) (fa "isDir" (EVar "b")) (fa "isFile" (EApp (EVar "not") (EVar "b"))) (fa "mtime" (EApp (EVar "intToFloat") (EVar "n"))))))) (EBinOp "==" (EBinOp "==" (EApp (EMethodRef "debug") (EVar "x")) (EApp (EMethodRef "debug") (EVar "y"))) (EVar "False"))))))
