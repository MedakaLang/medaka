# META
source_lines=1653
stages=DESUGAR,MARK
# SOURCE
-- Tests for the file primitives `stdlib/fs.mdk` builds on.

import array as A
import bytes as B
import file as F
import fs.{
  FileKind(..), copyFile, copyTree, editFile, entryKind, errCode, findProgram,
  fixtureFilesIn, glob, isDir, isFile, makeDirAll, makeDirAllDurably, readLines,
  replaceDurably, replaceDurablyBytes, stat, walkDir, walkFiles,
  walkFilesLenient, walkFilesLenientSkipping, walkFilesSkipping, walkTree
}
import io_error.{IoError(..), Kind(..), fromHostTextAt, newAt, toHostText}
import list.{sort}
import string.{contains, drop, endsWith, repeat, startsWith}
import path.{dirname, join, matchGlob}
import test.{
  Expectation, expectAll, expectEach, expectEqual, expectErrContains,
  expectFalse, expectOkThen, expectTrue, fail, pass
}
import io.{ownerOnlyMode, runVerb}
import test_process.{makeSymlink, scratchDir, withScratchDir}

-- `readFile` refuses a file that is not UTF-8 rather than decoding it lossily,
-- and its error names the path and the raw route.
test "readFile of a file that is not UTF-8 is an Err naming readFileBytes" =
  match scratchDir ()
    Err e => fail "no scratch directory: \{e}"
    Ok dir =>
      let path = join dir "not-utf8.bin"
      match writeFileBytes path [|0x61, 0xc0, 0xae|]
        Err e => fail "setup failed: \{e}"
        Ok _ =>
          expectErrContains
            "EILSEQ: \{path}: not valid UTF-8 (use readFileBytes for raw bytes)"
            (readFile path)

test "a dangling link names an entry and a trailing slash requires a directory" = withScratchDir
  (dir =>
    let link = join dir "link"
    match makeSymlink "missing" link
      Err e => fail e
      Ok _ => expectAll [
        expectTrue (pathEntryExists link),
        expectFalse (fileExists link),
        expectFalse (pathEntryExists (link ++ "/")),
        expectFalse (pathEntryExists (link ++ "/.")),
        expectTrue (pathEntryExists (dir ++ "/")),
        expectFalse (pathEntryExists (link ++ "\0")),
      ])

-- Moving a link changes what a name resolves to, so `rename` refuses one and
-- `renameLink`, which performs `FileLink`, moves it. Each refuses the other's
-- entries, and neither reads the link's text.
test "rename refuses a link and renameLink moves one" = withScratchDir (dir =>
  let link = join dir "link"
  let moved = join dir "moved"
  let file = join dir "file.txt"
  let prepared = do
    () <- writeFile file "text"
    makeSymlink "file.txt" link
  match prepared
    Err e => fail "setup failed: \{e}"
    Ok _ => expectAll [
      expectErrContains
        "ENOTCAPABLE: \{link} is a symbolic link, which rename does not move; renameLink moves one"
        (rename link moved),
      expectTrue (pathEntryExists link),
      expectErrContains "EINVAL: \{file}" (renameLink file moved),
      expectEqual (Ok ()) (renameLink link moved),
      expectFalse (pathEntryExists link),
      expectEqual (Ok "file.txt") (readLink moved),
      expectEqual (Ok ()) (rename file moved),
      expectEqual (Ok False) (isSymlink moved),
    ])

-- Only one final newline is dropped: a blank last line is a line.
test "readLines drops one final newline and the carriage return of each line" = withScratchDir
  (dir =>
    let linesOf text = do
      let path = join dir "lines.txt"
      () <- writeFile path text
      mapErr display (readLines path)
    expectAll [
      expectEqual (Ok []) (linesOf ""),
      expectEqual (Ok [""]) (linesOf "\n"),
      expectEqual (Ok ["a"]) (linesOf "a"),
      expectEqual (Ok ["a", "b"]) (linesOf "a\nb\n"),
      expectEqual (Ok ["a", "b"]) (linesOf "a\r\nb\r\n"),
      expectEqual (Ok ["a", "", "b", ""]) (linesOf "a\n\nb\n\n"),
      expectEqual (Ok ["a", ""]) (linesOf "a\n\r"),
    ])

-- The token a host `Err` opens with, `"Ok"` for a success.
codeOf : Result String a -> String
codeOf (Ok _) = "Ok"
codeOf (Err e) = errCode e

-- The code of an `fs` function's error, `"Ok"` for a success.
ioCode : Result IoError a -> String
ioCode (Ok _) = "Ok"
ioCode (Err e) = e.code

-- An `fs` result with its error as the host spells one, so a row pins the
-- code, the subject and the message together.
text : Result IoError a -> Result String a
text result = mapErr toHostText result

-- A lenient walk's answer with each error as the host spells one.
lenientText : (List String, List IoError) -> (List String, List String)
lenientText (files, errors) = (files, map toHostText errors)

-- The host's text `e`, read as an error about `path` and spelled back.
namePath : String -> String -> String
namePath path e = toHostText (fromHostTextAt path e)

-- A read the granted authority confines to `cfg/*`: a name that climbs out of
-- `cfg/` is refused, whether or not it exists.
readUnderCfg : String -> <FileRead "cfg/*"> Result String String
readUnderCfg name = readFile ("cfg/" ++ name)

-- `f.txt`, `bad.bin` (not UTF-8) and `full/inner`, a directory that is not empty.
buildErrorFixtures : String -> <FileRead, FileWrite> Result String Unit
buildErrorFixtures root = do
  () <- writeFile (join root "f.txt") "x"
  () <- writeFileBytes (join root "bad.bin") [|0x61, 0xc0, 0xae|]
  () <- mapErr display (makeDirAll (join root "full/inner"))
  Ok ()

-- Each host failure opens with its errno name.
test "file externs open an Err with the errno token of the failure" = withScratchDir
  (dir => match buildErrorFixtures dir
    Err e => fail "setup failed: \{e}"
    Ok _ => expectAll [
      expectEqual "ENOENT" (codeOf (readFile (join dir "absent"))),
      expectEqual "EISDIR" (codeOf (readFile dir)),
      expectEqual "EILSEQ" (codeOf (readFile (join dir "bad.bin"))),
      expectEqual "EEXIST" (codeOf (makeDir dir)),
      expectEqual "ENOTEMPTY" (codeOf (removeDir (join dir "full"))),
      expectEqual "ENOTDIR" (codeOf (listDir (join dir "f.txt"))),
      expectEqual "ENOTCAPABLE" (codeOf (readUnderCfg "../f.txt")),
    ])

test "makeDirAll of a directory that exists is Ok" =
  withScratchDir (dir => expectEqual (Ok ()) (makeDirAll dir))

-- `file.txt`, a regular file; `adir`, a directory; and links `dangling`,
-- `tofile` and `todir`.
buildMkdirFixtures : String ->
  <Exec, IO, FileRead, FileWrite> Result String Unit
buildMkdirFixtures root = do
  () <- writeFile (join root "file.txt") "x"
  () <- mapErr display (makeDirAll (join root "adir"))
  _ <- runVerb "ln" ["-s", "nowhere", join root "dangling"]
  _ <- runVerb "ln" ["-s", join root "file.txt", join root "tofile"]
  _ <- runVerb "ln" ["-s", join root "adir", join root "todir"]
  Ok ()

-- Runs `check` on a fresh scratch directory that `build` has filled.
withBuilt : (String -> <Exec, IO, FileRead, FileWrite> Result String Unit) ->
  (String -> <Exec, IO, FileRead, FileWrite> Expectation) ->
  <Exec, IO, FileRead, FileWrite> Expectation
withBuilt build check = withScratchDir (dir => match build dir
  Err e => fail "could not build the fixtures: \{e}"
  Ok _ => check dir)

withMkdirFixtures : (String -> <Exec, IO, FileRead, FileWrite> Expectation) ->
  <Exec, IO, FileRead, FileWrite> Expectation
withMkdirFixtures check = withBuilt buildMkdirFixtures check

test "makeDirAll of a regular file is an EEXIST Err" = withMkdirFixtures (dir =>
  expectEqual "EEXIST" (ioCode (makeDirAll (join dir "file.txt"))))

test "makeDirAll of a dangling link is an EEXIST Err" = withMkdirFixtures
  (dir => expectEqual "EEXIST" (ioCode (makeDirAll (join dir "dangling"))))

test "makeDirAll of a link to a file is an EEXIST Err" = withMkdirFixtures
  (dir => expectEqual "EEXIST" (ioCode (makeDirAll (join dir "tofile"))))

test "makeDirAll of a link to a directory is Ok" =
  withMkdirFixtures (dir => expectEqual (Ok ()) (makeDirAll (join dir "todir")))

test "makeDirAll of an existing directory named with a trailing slash is Ok" =
  withMkdirFixtures (dir => expectEqual (Ok ()) (makeDirAll (join dir "adir/")))

test "makeDirAll of a new nested path is Ok and creates it" = withMkdirFixtures
  (dir =>
    let nested = join dir "n1/n2/n3"
    expectEqual (Ok (), Ok True) (makeDirAll nested, isDir nested))

test "makeDirAll of a path below a regular file is an ENOTDIR Err" = withMkdirFixtures
  (dir =>
    expectEqual
      (Err "ENOTDIR: \{join dir "file.txt/sub"}: Not a directory")
      (text (makeDirAll (join dir "file.txt/sub"))))

test "makeDirAll of a path below a dangling link is an ENOENT Err" = withMkdirFixtures
  (dir => expectAll [
    expectEqual "ENOENT" (ioCode (makeDirAll (join dir "dangling/x"))),
    expectEqual "ENOENT" (ioCode (makeDirAll (join dir "dangling/x/y"))),
  ])

-- `makeDirAllDurably` answers a path that is not an existing directory as
-- `makeDirAll` does, and `isDir` is not `Ok True` at a dangling link (it answers
-- `ENOENT`), so the link reaches `makeDirAll` and its `EEXIST`.
test "makeDirAllDurably of a dangling link is an EEXIST Err" = withMkdirFixtures
  (dir =>
    expectEqual "EEXIST" (ioCode (makeDirAllDurably (join dir "dangling"))))

test "makeDirAllDurably of a regular file is an EEXIST Err" = withMkdirFixtures
  (dir =>
    expectEqual "EEXIST" (ioCode (makeDirAllDurably (join dir "file.txt"))))

test "makeDirAllDurably of a link to a file is an EEXIST Err" = withMkdirFixtures
  (dir => expectEqual "EEXIST" (ioCode (makeDirAllDurably (join dir "tofile"))))

test "makeDirAllDurably of /dev/null is an EEXIST Err" =
  expectEqual "EEXIST" (ioCode (makeDirAllDurably "/dev/null"))

test "makeDirAllDurably below a dangling link is the ENOENT Err of makeDirAll" = withMkdirFixtures
  (dir => expectAll [
    expectEqual "ENOENT" (ioCode (makeDirAllDurably (join dir "dangling/x"))),
    expectEqual
      (Err "ENOENT: \{join dir "dangling/x"}: No such file or directory")
      (text (makeDirAllDurably (join dir "dangling/x"))),
  ])

test "makeDirAllDurably two levels below a dangling link is the ENOENT Err of makeDirAll" = withMkdirFixtures
  (dir => expectAll [
    expectEqual "ENOENT" (ioCode (makeDirAllDurably (join dir "dangling/x/y"))),
    expectEqual
      (Err "ENOENT: \{join dir "dangling/x/y"}: No such file or directory")
      (text (makeDirAllDurably (join dir "dangling/x/y"))),
  ])

test "makeDirAllDurably of an existing directory is Ok" = withMkdirFixtures
  (dir => expectEqual (Ok ()) (makeDirAllDurably (join dir "adir")))

test "makeDirAllDurably of a link to a directory is Ok" = withMkdirFixtures
  (dir => expectEqual (Ok ()) (makeDirAllDurably (join dir "todir")))

test "makeDirAllDurably of a new nested path is Ok and creates it" = withMkdirFixtures
  (dir =>
    let nested = join dir "n1/n2/n3"
    expectEqual (Ok (), Ok True) (makeDirAllDurably nested, isDir nested))

test "makeDirAllDurably below a regular file is the ENOTDIR Err of makeDirAll" = withMkdirFixtures
  (dir => expectAll [
    expectEqual
      (Err "ENOTDIR: \{join dir "file.txt/sub"}: Not a directory")
      (text (makeDirAllDurably (join dir "file.txt/sub"))),
    expectEqual
      (Err "ENOTDIR: \{join dir "tofile/x/y"}: Not a directory")
      (text (makeDirAllDurably (join dir "tofile/x/y"))),
  ])

-- A nested tree: two directories under the root, one of them holding a
-- directory of its own, several files in each.
buildTree : String -> <FileRead, FileWrite> Result String Unit
buildTree root = do
  () <- mapErr display (makeDirAll (join root "sub/deep"))
  () <- mapErr display (makeDirAll (join root "zed"))
  () <- writeFile (join root "a.txt") "a"
  () <- writeFile (join root "sub/b.txt") "b"
  () <- writeFile (join root "sub/c.txt") "c"
  () <- writeFile (join root "sub/deep/d.txt") "d"
  () <- writeFile (join root "zed/e.txt") "e"
  () <- writeFile (join root "zed/f.txt") "f"
  () <- writeFile (join root "g.txt") "g"
  Ok ()

-- The walk the spec describes, written without an accumulator: each entry of
-- `listDir` in turn, a subdirectory followed by its own contents. `walkDir`
-- must produce this order for any host `listDir` order.
expectedWalk : String -> <FileRead> Result String (List String)
expectedWalk dir = do
  names <- listDir dir
  expectedEntries dir names

expectedEntries : String ->
  List String ->
  <FileRead> Result String (List String)
expectedEntries _ [] = Ok []
expectedEntries dir (name :: rest) =
  let full = join dir name
  match mapErr display (isDir full)
    Err e => Err e
    Ok False => map (full :: _) (expectedEntries dir rest)
    Ok True => do
      sub <- expectedWalk full
      tail <- expectedEntries dir rest
      Ok (full :: sub ++ tail)

walkOrderCheck : String -> <Exec, IO, FileRead, FileWrite> Expectation
walkOrderCheck dir = match buildTree dir
  Err e => fail "could not build the tree: \{e}"
  Ok _ => match (walkDir dir, expectedWalk dir)
    (Ok got, Ok want) => expectEqual want got
    (Err e, _) => fail "walkDir failed: \{e}"
    (_, Err e) => fail "the reference walk failed: \{e}"

-- `walkDir` lists a nested tree in document order: each directory is followed
-- by its contents, and a nested result stays in place.
test "walkDir lists a nested tree in document order, each directory before its contents" =
  withScratchDir walkOrderCheck

-- `n` empty files named `f1`..`fn` under `dir`.
writeEmptyFiles : String -> Int -> <FileWrite> Result String Unit
writeEmptyFiles dir n
  | n == 0 = Ok ()
  | otherwise = match writeFile (join dir "f\{intToString n}") ""
    Err e => Err e
    Ok _ => writeEmptyFiles dir (n - 1)

-- `dirs` directories `d1`..`dn` of `files` empty files each under `root`.
buildWide : String -> Int -> Int -> <FileRead, FileWrite> Result String Unit
buildWide root dirs0 files = go dirs0
  where
    go dirs
      | dirs == 0 = Ok ()
      | otherwise =
        let dir = join root "d\{intToString dirs}"
        match mapErr display (makeDirAll dir)
          Err e => Err e
          Ok _ => match writeEmptyFiles dir files
            Err e => Err e
            Ok _ => go (dirs - 1)

-- `walk` over a fresh tree of 30 directories of 1000 files: `count` results.
wideCheck : Int ->
  (String -> <FileRead> Result IoError (List String)) ->
  String ->
  <Exec, IO, FileRead, FileWrite> Expectation
wideCheck count walk dir = match buildWide dir 30 1000
  Err e => fail "could not build the tree: \{e}"
  Ok _ => expectEqual (Ok count) (map length (walk dir))

-- A result wider than the interpreter's recursion cap (25000): under `medaka
-- run`, which has no tail calls, any pass whose depth is the entry count
-- overflows.  This test runs natively, so it pins only the count.
test "walkDir returns every entry of a tree of 30030 entries" =
  withScratchDir (wideCheck 30030 walkDir)

-- # editFile

-- The text and modification time of a file, as one value to compare.
fileState : String -> <FileRead> Result String (String, Float)
fileState path = do
  text <- readFile path
  st <- mapErr display (stat path)
  Ok (text, st.mtime)

-- Writes `before` to a fresh file, waits long enough for a rewrite to move the
-- modification time (`stat` reports whole seconds), then runs `edit` on it and reports the file's state
-- before and after together with the edit's own result.
editOutcome : String ->
  String ->
  (String -> Result String String) ->
  <Exec, IO, FileRead, FileWrite> Result String ((String, Float), (String, Float), Result IoError Unit)
editOutcome dir before edit = do
  let path = join dir "target.txt"
  () <- writeFile path before
  s0 <- fileState path
  _ <- runVerb "sleep" ["1.1"]
  let r = editFile path edit
  s1 <- fileState path
  Ok (s0, s1, r)

test "editFile on an Err from the function writes nothing and is InvalidData about the path" = withScratchDir
  (dir => match editOutcome dir "abc" (_ => Err "nope")
    Err e => fail "setup failed: \{e}"
    Ok (s0, s1, r) =>
      let path = join dir "target.txt"
      expectAll [
        expectEqual (s0, Err "\{path}: nope") (s1, mapErr display r),
        expectEqual
          (Err (InvalidData, Some path, "nope"))
          (mapErr (e => (e.kind, e.subject, e.message)) r),
      ])

test "editFile names the path in front of the function's own text, whatever it begins with" = withScratchDir
  (dir => match editOutcome dir "abc" (_ => Err "ERROR: parse failed")
    Err e => fail "setup failed: \{e}"
    Ok (s0, s1, r) =>
      expectEqual
        (s0, Err "\{join dir "target.txt"}: ERROR: parse failed")
        (s1, mapErr display r))

test "editFile with an Ok that changes nothing leaves text and mtime alone" = withScratchDir
  (dir => match editOutcome dir "abc" Ok
    Err e => fail "setup failed: \{e}"
    Ok (s0, s1, r) => expectEqual (s0, Ok ()) (s1, r))

test "editFile writes when the text changes" = withScratchDir
  (dir => match editOutcome dir "abc" (s => Ok (s ++ "d"))
    Err e => fail "setup failed: \{e}"
    Ok ((t0, m0), (t1, m1), r) =>
      expectEqual ("abc", "abcd", True, Ok ()) (t0, t1, m1 > m0, r))

test "editFile runs a function that reads another file" = withScratchDir (dir =>
  let path = join dir "target.txt"
  let other = join dir "other.txt"
  let appendOther text = map (text ++ _) (readFile other)
  let outcome = do
    () <- writeFile path "abc"
    () <- writeFile other "def"
    () <- mapErr toHostText (editFile path appendOther)
    readFile path
  expectEqual (Ok "abcdef") outcome)

test "editFile of a file that is not UTF-8 names the path once" = withScratchDir
  (dir =>
    let path = join dir "not-utf8.bin"
    match writeFileBytes path [|0x61, 0xc0, 0xae|]
      Err e => fail "setup failed: \{e}"
      Ok _ =>
        expectEqual (map (_ => ()) (readFile path)) (text (editFile path Ok)))

-- A read-only file refuses the write open, except for root, which ignores
-- the mode, so the test passes without asserting when it runs as root.
test "editFile on a write failure names the path" = withScratchDir (dir =>
  let path = join dir "readonly.txt"
  match (
    writeFile path "abc",
    runVerb "chmod" ["444", path],
    runVerb "id" ["-u"],
  )
    (Ok _, Ok _, Ok (0, uid, _)) =>
      if uid == "0\n" then
        pass
      else
        expectErrContains "\{path}: " (text (editFile path (_ => Ok "x")))
    _ => fail "setup failed")

test "editFile on a missing file is an Err naming the path" = withScratchDir
  (dir =>
    expectErrContains
      (join dir "absent.txt")
      (text (editFile (join dir "absent.txt") Ok)))

-- # walkFiles, walkFilesSkipping, glob

-- Files `a.txt`, `m.mdk`, `sub/b.txt`, `sub/x.mdk`, `sub/deep/d.mdk`,
-- `zed/e.txt`, and an `empty/inner` directory holding no file.
buildGlobTree : String -> <FileRead, FileWrite> Result String Unit
buildGlobTree root = do
  () <- mapErr display (makeDirAll (join root "sub/deep"))
  () <- mapErr display (makeDirAll (join root "zed"))
  () <- mapErr display (makeDirAll (join root "empty/inner"))
  () <- writeFile (join root "zed/e.txt") "e"
  () <- writeFile (join root "sub/deep/d.mdk") "d"
  () <- writeFile (join root "sub/x.mdk") "x"
  () <- writeFile (join root "sub/b.txt") "b"
  () <- writeFile (join root "m.mdk") "m"
  () <- writeFile (join root "a.txt") "a"
  Ok ()

-- Runs `check` on a fresh tree under a scratch directory.
withGlobTree : (String -> <Exec, IO, FileRead, FileWrite> Expectation) ->
  <Exec, IO, FileRead, FileWrite> Expectation
withGlobTree check = withBuilt buildGlobTree check

rooted : String -> List String -> List String
rooted dir names = map (join dir) names

test "walkFiles lists only files, in sorted order" = withGlobTree (dir =>
  expectEqual
    (Ok
      (rooted dir [
        "a.txt", "m.mdk", "sub/b.txt", "sub/deep/d.mdk", "sub/x.mdk",
        "zed/e.txt"
      ]))
    (walkFiles dir))

test "walkFiles of a directory with no files is Ok []" =
  withGlobTree (dir => expectEqual (Ok []) (walkFiles (join dir "empty")))

test "walkFiles of a missing root is an Err naming the root and the host's message" = withGlobTree
  (dir =>
    let root = join dir "absent"
    expectErrContains "\{root}: " (walkFiles root))

-- `ok.txt`, and a file named by the one byte 0xff, which is not UTF-8 and
-- which no `String` can spell, so `sh` makes it and, since `removeTree`
-- leaves such an entry in place, removes it again.
withByteNamedFile : (String -> <Exec "sh", FileRead, FileWrite> Expectation) ->
  <Exec "sh", FileRead, FileWrite> Expectation
withByteNamedFile check = withScratchDir (dir =>
  let script = "printf x > \"$1/$(printf '\\377')\"; printf y > \"$1/ok.txt\""
  match runVerb "sh" ["-c", script, "sh", dir]
    Ok (0, _, _) =>
      let result = check dir
      match runVerb "sh" ["-c", "rm -f \"$1\"/*", "sh", dir]
        Ok (0, _, _) => result
        other => fail "cleanup failed: \{debug other}"
    other => fail "setup failed: \{debug other}")

test "a walk names an entry whose name is not UTF-8 as such, and the lenient walk goes on past it" = withByteNamedFile
  (dir =>
    let said =
      "EILSEQ: \{join dir "\u{fffd}"}: the name of this entry is not UTF-8, so no path names it"
    expectAll [
      expectEqual (Err said) (text (walkFiles dir)),
      expectEqual
        ([join dir "ok.txt"], [said])
        (lenientText (walkFilesLenient dir)),
      expectEqual (Err InvalidData) (mapErr (e => e.kind) (walkFiles dir)),
    ])

test "walkFilesSkipping of a missing root is an Err naming the root" = withGlobTree
  (dir =>
    let root = join dir "absent"
    expectErrContains "\{root}: " (walkFilesSkipping (_ => False) root))

test "walkFilesSkipping does not enter a directory the predicate accepts" = withGlobTree
  (dir =>
    expectEqual
      (Ok (rooted dir ["a.txt", "m.mdk", "zed/e.txt"]))
      (walkFilesSkipping (contains "/sub") dir))

-- A predicate with an effect of its own: it reads the directory it is asked
-- about, and notes each path it was asked.
holdsX : Ref (List String) -> String -> <FileRead> Bool
holdsX asked path =
  asked := path :: !asked
  resultOr False (isFile (join path "x.mdk"))

test "walkFilesSkipping asks a predicate that reads once for each directory it reaches" = withGlobTree
  (dir =>
    let asked = Ref []
    let walked = walkFilesSkipping (holdsX asked) dir
    expectEqual
      (
        Ok (rooted dir ["a.txt", "m.mdk", "zed/e.txt"]),
        rooted dir ["empty", "empty/inner", "sub", "zed"],
      )
      (walked, sort !asked))

test "walkFilesLenientSkipping asks a predicate that reads once for each directory it reaches" = withGlobTree
  (dir =>
    let asked = Ref []
    let walked = walkFilesLenientSkipping (holdsX asked) dir
    expectEqual
      (
        (rooted dir ["a.txt", "m.mdk", "zed/e.txt"], []),
        rooted dir ["empty", "empty/inner", "sub", "zed"],
      )
      (walked, sort !asked))

test "walkFilesSkipping never tests the root itself" = withGlobTree (dir =>
  let sub = join dir "sub"
  expectEqual
    (Ok (rooted dir ["sub/b.txt", "sub/deep/d.mdk", "sub/x.mdk"]))
    (walkFilesSkipping (== sub) sub))

test "glob matches within one directory with *" = withGlobTree (dir =>
  expectEqual (Ok (rooted dir ["m.mdk"])) (glob (join dir "*.mdk")))

test "glob with ** crosses directories, zero included" = withGlobTree (dir =>
  expectEqual
    (Ok (rooted dir ["sub/deep/d.mdk", "sub/x.mdk"]))
    (glob (join dir "sub/**/*.mdk")))

test "glob of a path without a wildcard names that file" = withGlobTree (dir =>
  expectEqual (Ok [join dir "m.mdk"]) (glob (join dir "m.mdk")))

test "glob of a missing path without a wildcard is Ok []" =
  withGlobTree (dir => expectEqual (Ok []) (glob (join dir "nope.mdk")))

test "glob of a directory path without a wildcard is Ok []" =
  withGlobTree (dir => expectEqual (Ok []) (glob (join dir "sub")))

test "glob under a missing prefix directory is an Err naming it" = withGlobTree
  (dir =>
    let prefix = join dir "absent"
    expectErrContains "\{prefix}: " (glob (join prefix "*.mdk")))

-- `dang/top.txt`, and `dang/deep/broken`, a link to a file that does not exist.
buildDangling : String -> <Exec, IO, FileRead, FileWrite> Result String Unit
buildDangling root = do
  () <- mapErr display (makeDirAll (join root "dang/deep"))
  () <- writeFile (join root "dang/top.txt") "t"
  _ <- runVerb "ln" ["-s", "nowhere", join root "dang/deep/broken"]
  Ok ()

withDangling : (String -> <Exec, IO, FileRead, FileWrite> Expectation) ->
  <Exec, IO, FileRead, FileWrite> Expectation
withDangling check = withBuilt buildDangling check

-- The dangling link lies below the depth the pattern can reach, so a walk
-- that examined it would be an `Err`.
test "glob does not examine entries below the depth its pattern reaches" = withDangling
  (dir =>
    expectEqual (Ok [join dir "dang/top.txt"]) (glob (join dir "dang/*.txt")))

test "glob with a ** segment walks the whole tree and meets the dangling link" = withDangling
  (dir =>
    expectErrContains
      (join dir "dang/deep/broken: ")
      (glob (join dir "dang/**/*.txt")))

test "walkDir names the entry it cannot examine" = withDangling (dir =>
  expectErrContains (join dir "dang/deep/broken: ") (walkDir dir))

test "walkDir of a missing root is an Err naming the root" = withScratchDir
  (dir =>
    let root = join dir "absent"
    expectErrContains "\{root}: " (walkDir root))

test "walkFiles names the entry that failed" = withDangling (dir =>
  expectErrContains (join dir "dang/deep/broken: ") (walkFiles dir))

test "glob of two segments reaches exactly two levels" = withGlobTree (dir =>
  expectEqual (Ok (rooted dir ["sub/b.txt"])) (glob (join dir "sub/*.txt")))

-- The files of `dir` by name, sorted: the answer `glob "*"` must read as.
topFiles : List String -> <FileRead> Result String (List String)
topFiles [] = Ok []
topFiles (n :: rest) = match mapErr display (isFile n)
  Err e => Err e
  Ok True => map (n :: _) (topFiles rest)
  Ok False => topFiles rest

test "glob with an empty prefix reads as the pattern does, without ./" =
  match listDir "."
    Err e => fail "listDir failed: \{e}"
    Ok names =>
      expectEqual (map sort (topFiles names)) (mapErr display (glob "*"))

test "walkFiles returns every file of a tree of 30030 entries" =
  withScratchDir (wideCheck 30000 walkFiles)

-- A name that sorts before `/` ("a b", "a-d", "a.c") comes before the contents
-- of the directory `a`, as plain string order on the full paths says.
test "walkFiles orders by whole path when a name sorts before the slash" = withScratchDir
  (dir => match buildTricky dir
    Err e => fail "setup failed: \{e}"
    Ok _ =>
      expectEqual
        (Ok (rooted dir ["a b", "a-d", "a.c", "a/x"]))
        (walkFiles dir))

buildTricky : String -> <FileRead, FileWrite> Result String Unit
buildTricky dir = do
  () <- mapErr display (makeDirAll (join dir "a"))
  () <- writeFile (join dir "a/x") ""
  () <- writeFile (join dir "a b") ""
  () <- writeFile (join dir "a-d") ""
  () <- writeFile (join dir "a.c") ""
  Ok ()

-- # glob and dot directories

-- Files `.env`, `a.mdk`, `.git/config`, `.git/objects/x`, `.git/.hidden/y`,
-- `.venv/lib/z.mdk`, `sub/b.mdk`, `sub/inner/c.mdk`, `sub/inner/.hid`,
-- `sub/.dot/d.mdk`, and the directory `empty/nested`, which holds no file.
buildDotTree : String -> <FileRead, FileWrite> Result String Unit
buildDotTree root = do
  () <- mapErr display (makeDirAll (join root ".git/objects"))
  () <- mapErr display (makeDirAll (join root ".git/.hidden"))
  () <- mapErr display (makeDirAll (join root ".venv/lib"))
  () <- mapErr display (makeDirAll (join root "sub/inner"))
  () <- mapErr display (makeDirAll (join root "sub/.dot"))
  () <- mapErr display (makeDirAll (join root "empty/nested"))
  () <- writeFile (join root ".env") "e"
  () <- writeFile (join root "a.mdk") "a"
  () <- writeFile (join root ".git/config") "c"
  () <- writeFile (join root ".git/objects/x") "x"
  () <- writeFile (join root ".git/.hidden/y") "y"
  () <- writeFile (join root ".venv/lib/z.mdk") "z"
  () <- writeFile (join root "sub/b.mdk") "b"
  () <- writeFile (join root "sub/inner/c.mdk") "c"
  () <- writeFile (join root "sub/inner/.hid") "h"
  () <- writeFile (join root "sub/.dot/d.mdk") "d"
  Ok ()

withDotTree : (String -> <Exec, IO, FileRead, FileWrite> Expectation) ->
  <Exec, IO, FileRead, FileWrite> Expectation
withDotTree check = withBuilt buildDotTree check

-- Every file and every directory under `root` (a directory with a trailing
-- slash, `root` itself included), as the unpruned walk of `walkDir`.
everyCandidate : String -> <FileRead> Result String (List String)
everyCandidate root = do
  paths <- mapErr display (walkDir root)
  map ("\{root}/" :: _) (slashDirs paths)

slashDirs : List String -> <FileRead> Result String (List String)
slashDirs [] = Ok []
slashDirs (p :: rest) = do
  d <- mapErr display (isDir p)
  let marked = if d then "\{p}/" else p
  map (marked :: _) (slashDirs rest)

-- The answer `glob` must give: the candidates `matchGlob` accepts, files for
-- a pattern without a trailing slash and directories for one with.
oracle : String -> String -> <FileRead> Result String (List String)
oracle dir pattern =
  map
    (cs =>
      sort
        (filter
          (c => matchGlob pattern c && endsWith "/" c == endsWith "/" pattern)
          cs))
    (everyCandidate dir)

globAgrees : String -> String -> <FileRead> (String, Expectation)
globAgrees dir pattern =
  let full = join dir pattern
  (pattern, expectEqual (oracle dir full) (mapErr display (glob full)))

test "glob equals the unpruned matchGlob filter on every pattern" = withDotTree
  (dir =>
    expectEach
      (map (globAgrees dir) [
        "**/*", "**/*.mdk", "*", ".git/**", "sub/*/", "**/", ".*/", ".git/**/",
        "**/.*", "sub/**/*.mdk", "**/x", ".venv/**/*.mdk", "*/config", "sub/*",
        "empty/**/"
      ]))

test "glob with ** skips dot directories but reaches dotfiles" = withDotTree
  (dir => expectEach [
    (
      "**/*",
      expectEqual
        (Ok
          (rooted dir [
            ".env", "a.mdk", "sub/b.mdk", "sub/inner/.hid", "sub/inner/c.mdk"
          ]))
        (glob (join dir "**/*")),
    ),
    (
      "**/*.mdk",
      expectEqual
        (Ok (rooted dir ["a.mdk", "sub/b.mdk", "sub/inner/c.mdk"]))
        (glob (join dir "**/*.mdk")),
    ),
    (
      "**/.*",
      expectEqual
        (Ok (rooted dir [".env", "sub/inner/.hid"]))
        (glob (join dir "**/.*")),
    ),
    ("**/x", expectEqual (Ok []) (glob (join dir "**/x"))),
    (
      "sub/**/*.mdk",
      expectEqual
        (Ok (rooted dir ["sub/b.mdk", "sub/inner/c.mdk"]))
        (glob (join dir "sub/**/*.mdk")),
    ),
  ])

test "glob with * matches dot names, and a literal dot directory is entered" = withDotTree
  (dir => expectEach [
    (
      "*",
      expectEqual (Ok (rooted dir [".env", "a.mdk"])) (glob (join dir "*")),
    ),
    (
      ".git/**",
      expectEqual
        (Ok (rooted dir [".git/config", ".git/objects/x"]))
        (glob (join dir ".git/**")),
    ),
    (
      "*/config",
      expectEqual (Ok (rooted dir [".git/config"])) (glob (join dir "*/config")),
    ),
    (
      ".venv/**/*.mdk",
      expectEqual
        (Ok (rooted dir [".venv/lib/z.mdk"]))
        (glob (join dir ".venv/**/*.mdk")),
    ),
  ])

test "glob with a trailing slash finds directories, written with the slash" = withDotTree
  (dir => expectEach [
    (
      "sub/*/",
      expectEqual
        (Ok (rooted dir ["sub/.dot/", "sub/inner/"]))
        (glob (join dir "sub/*/")),
    ),
    (
      "**/",
      expectEqual
        (Ok
          ("\{dir}/"
            :: rooted dir ["empty/", "empty/nested/", "sub/", "sub/inner/"]))
        (glob (join dir "**/")),
    ),
    (
      ".*/",
      expectEqual (Ok (rooted dir [".git/", ".venv/"])) (glob (join dir ".*/")),
    ),
    (
      ".git/**/",
      expectEqual
        (Ok (rooted dir [".git/", ".git/objects/"]))
        (glob (join dir ".git/**/")),
    ),
    (
      "sub/",
      expectEqual (Ok [join dir "sub/"]) (glob (join dir "sub/")),
    ),
    ("a.mdk/", expectEqual (Ok []) (glob (join dir "a.mdk/"))),
  ])

test "glob of a trailing-slash pattern under a missing prefix is an Err" = withDotTree
  (dir =>
    let prefix = join dir "absent"
    expectErrContains "\{prefix}: " (glob (join prefix "*/")))

-- The dangling link sits inside a dot directory the pattern cannot reach, so
-- a walk that entered it would report an `Err`.
test "glob does not enter a dot directory its pattern cannot reach" = withDangling
  (dir => expectAll [
    expectOkThen
      ((code, _, _) => expectEqual 0 code)
      (runVerb "mv" [join dir "dang/deep", join dir "dang/.deep"]),
    expectEqual (Ok [join dir "dang/top.txt"]) (glob (join dir "dang/**/*.txt")),
  ])

-- `/dev/full` opens for writing and refuses every byte with ENOSPC, which stdio
-- reports at the close. The device is absent on macOS, where these pass
-- without asserting.
test "writeFile to a full device is an Err" =
  if fileExists "/dev/full" then
    expectErrContains "No space left" (writeFile "/dev/full" "hello")
  else
    pass

test "appendFile to a full device is an Err" =
  if fileExists "/dev/full" then
    expectErrContains "No space left" (appendFile "/dev/full" "hello")
  else
    pass

test "writeFileBytes to a full device is an Err" =
  if fileExists "/dev/full" then
    expectErrContains "No space left" (writeFileBytes "/dev/full" [|1, 2, 3|])
  else
    pass

copyBinaryAndAliases : String -> <Exec, IO, FileRead, FileWrite> Expectation
copyBinaryAndAliases dir =
  let src = join dir "source"
  let dst = join dir "destination"
  let link = join dir "hardlink"
  let symlink = join dir "symlink"
  let payload = A.makeWith 140000 (i => i % 256)
  let outcome = do
    () <- writeFileBytes src payload
    () <- mapErr display (copyFile src dst)
    () <- mapErr display (copyFile src src)
    (code, _, err) <- runVerb "ln" [src, link]
    if code /= 0 then
      Err err
    else do
      () <- mapErr display (copyFile src link)
      (symlinkCode, _, symlinkErr) <- runVerb "ln" ["-s", src, symlink]
      if symlinkCode /= 0 then
        Err symlinkErr
      else do
        () <- mapErr display (copyFile src symlink)
        source <- readFileBytes src
        destination <- readFileBytes dst
        linked <- readFileBytes link
        symbolic <- readFileBytes symlink
        Ok (map B.fromArray [source, destination, linked, symbolic])
  expectEqual
    (Ok [
      B.fromArray payload,
      B.fromArray payload,
      B.fromArray payload,
      B.fromArray payload,
    ])
    outcome

test "copyFile preserves binary payload through multiple blocks and aliases" =
  withScratchDir copyBinaryAndAliases

test "copyFile leaves its destination alone when the source is missing" = withScratchDir
  (dir =>
    let destination = join dir "destination"
    match writeFile destination "preserved"
      Err err => fail err
      Ok _ => match copyFile (join dir "missing") destination
        Ok _ => fail "copying a missing file succeeded"
        Err _ => expectEqual (Ok "preserved") (readFile destination))

test "copyFile reports write and close failures" =
  if fileExists "/dev/full" then
    withScratchDir (dir =>
      let source = join dir "source"
      match writeFile source "hello"
        Err err => fail err
        Ok _ => expectErrContains "No space left" (copyFile source "/dev/full"))
  else
    pass

test "errCode reads the token that opens a message" = expectAll [
  expectEqual "ENOENT" (errCode "ENOENT: No such file or directory"),
  expectEqual "EAI_NONAME" (errCode "EAI_NONAME: Name or service not known"),
  expectEqual
    "ENOTCAPABLE"
    (errCode "ENOTCAPABLE: a is outside the granted authority [\"b\"]"),
]

test "errCode is empty when no token opens the message" = expectAll [
  expectEqual "" (errCode ""),
  expectEqual "" (errCode "boom"),
  expectEqual "" (errCode "ENOENT"),
  expectEqual "" (errCode ": x"),
  expectEqual "" (errCode "enoent: x"),
  expectEqual "" (errCode "E: x"),
  expectEqual "" (errCode "Not a directory"),
]

prop "errCode of a string with no colon-space is empty" (s : String) =
  contains ": " s || errCode s == ""

test "an error read about a path keeps its token first and names the path once" = expectAll
  [
    expectEqual "ENOENT: p: x" (namePath "p" "ENOENT: x"),
    expectEqual "p: boom" (namePath "p" "boom"),
    expectEqual "ENOENT: p: x" (namePath "p" "ENOENT: p: x"),
  ]

-- `fixtureFilesIn` reads one level; `withGlobTree` has files at two levels
-- and a directory (`empty`) holding only a subdirectory.
test "fixtureFilesIn lists only the top-level files, sorted" = withGlobTree
  (dir => expectEqual (Ok (rooted dir ["a.txt", "m.mdk"])) (fixtureFilesIn dir))

test "fixtureFilesIn of a directory holding only subdirectories is the floor Err" = withGlobTree
  (dir =>
    let root = join dir "empty"
    expectEqual
      (Err "ENOENT: \{root}: no fixture files found")
      (fixtureFilesIn root))

test "fixtureFilesIn names the entry it cannot examine" = withDangling (dir =>
  let deep = join dir "dang/deep"
  expectEqual
    (Err "ENOENT: \{join deep "broken"}: No such file or directory")
    (fixtureFilesIn deep))

test "examining a missing path names it" = withGlobTree (dir =>
  let absent = join dir "absent"
  let named = "ENOENT: \{absent}: No such file or directory"
  expectEqual
    [Err named, Err named, Err named]
    [
      text (isDir absent),
      text (isFile absent),
      map (_ => False) (text (stat absent)),
    ])

test "a failed primitive names the path it failed on" = withScratchDir (dir =>
  let absent = join dir "absent"
  let below = join absent "x"
  let named = e => Err "\{e}: \{absent}: No such file or directory"
  let belowNamed = Err "ENOENT: \{below}: No such file or directory"
  expectAll [
    expectEqual
      [named "ENOENT", named "ENOENT", named "ENOENT", named "ENOENT"]
      [
        map (_ => ()) (readFile absent),
        map (_ => ()) (readFileBytes absent),
        map (_ => ()) (statFile absent),
        map (_ => ()) (listDir absent),
      ],
    expectEqual
      [belowNamed, belowNamed, belowNamed]
      [
        writeFile below "a",
        writeFileBytes below [|1|],
        makeDir below,
      ],
    expectEqual
      [named "ENOENT", named "ENOENT"]
      [removeFile absent, rename absent (join dir "other")],
    expectEqual
      (Err "EISDIR: \{dir}: Is a directory")
      (map (_ => ()) (readFile dir)),
    expectEqual
      (Err "EISDIR: \{dir}: Is a directory")
      (map (_ => ()) (readFileBytes dir)),
  ])

test "an error that already names the path is not named twice" =
  let refused =
    "ENOTCAPABLE: cfg/../x is outside the granted authority [\"cfg/*\"]"
  expectEqual
    [refused, "ENOENT: cfg/y: No such file or directory"]
    [
      namePath "cfg/../x" refused,
      namePath "cfg/y" "ENOENT: No such file or directory",
    ]

test "fixtureFilesIn of a missing directory is the host's listDir Err" = withGlobTree
  (dir =>
    expectEqual
      (Err "ENOENT: \{join dir "absent"}: No such file or directory")
      (fixtureFilesIn (join dir "absent")))

-- The source tree of the `copyTree` rows: `buildGlobTree`'s, which holds an
-- empty directory chain, plus a file of non-text bytes.
withSourceTree : (String -> String -> <Exec, IO, FileRead, FileWrite> Expectation) ->
  <Exec, IO, FileRead, FileWrite> Expectation
withSourceTree check = withScratchDir (dir =>
  let src = join dir "src"
  match buildGlobTree src
    Err e => fail "could not build the tree: \{e}"
    Ok _ =>
      match writeFileBytes (join src "sub/bin.dat") [|0, 255, 10, 128, 97|]
        Err e => fail "could not write the binary file: \{e}"
        Ok _ => check src (join dir "dst"))

relativeTo : String -> String -> String
relativeTo root p = drop (stringLength root + 1) p

-- Every file under `root` with its bytes, named relative to `root`.
contents : String -> <FileRead> Result String (List (String, Array Int))
contents root = do
  files <- text (walkFiles root)
  readEach root files

readEach : String ->
  List String ->
  <FileRead> Result String (List (String, Array Int))
readEach _ [] = Ok []
readEach root (p :: rest) = do
  bytes <- readFileBytes p
  more <- readEach root rest
  Ok ((relativeTo root p, bytes) :: more)

-- Every path under `root`, directories included, in plain string order and
-- relative to `root`.
entries : String -> <FileRead> Result String (List String)
entries root =
  map
    (paths => sort (map (relativeTo root) paths))
    (mapErr display (walkDir root))

treeEntries : List String
treeEntries = [
  "a.txt", "empty", "empty/inner", "m.mdk", "sub", "sub/b.txt", "sub/bin.dat",
  "sub/deep", "sub/deep/d.mdk", "sub/x.mdk", "zed", "zed/e.txt"
]

test "copyTree copies a nested tree, an empty directory included, byte for byte" = withSourceTree
  (src dst =>
    let outcome = do
      () <- mapErr display (copyTree src dst)
      before <- contents src
      after <- contents dst
      srcEntries <- entries src
      dstEntries <- entries dst
      Ok (before, after, srcEntries, dstEntries)
    expectOkThen
      ((before, after, srcEntries, dstEntries) => expectAll [
        expectEqual before after,
        expectEqual 7 (length after),
        expectEqual treeEntries srcEntries,
        expectEqual treeEntries dstEntries,
      ])
      outcome)

test "copyTree refuses an existing file as dst and writes nothing" = withSourceTree
  (src dst => match writeFile dst "keep"
    Err e => fail "setup failed: \{e}"
    Ok _ => expectAll [
      expectEqual
        (Err "EEXIST: \{dst}: already exists")
        (text (copyTree src dst)),
      expectEqual (Ok "keep") (readFile dst),
    ])

test "copyTree refuses an existing directory as dst and writes nothing" = withSourceTree
  (src dst => match makeDirAll dst
    Err e => fail "setup failed: \{e}"
    Ok _ => expectAll [
      expectEqual
        (Err "EEXIST: \{dst}: already exists")
        (text (copyTree src dst)),
      expectEqual (Ok []) (text (walkDir dst)),
    ])

test "copyTree refuses an empty dst and writes nothing" = withSourceTree
  (src _ =>
    let before = listDir "."
    expectAll [
      expectEqual (Err "ENOENT: copyTree: empty path") (text (copyTree src "")),
      expectEqual before (listDir "."),
    ])

test "copyTree refuses an empty src and creates no dst" = withSourceTree
  (_ dst => expectAll [
    expectEqual (Err "ENOENT: copyTree: empty path") (text (copyTree "" dst)),
    expectFalse (fileExists dst),
  ])

test "copyTree refuses a dangling symbolic link as dst, however many slashes follow it, and does not create its target" = withSourceTree
  (src dst =>
    let target = join (dirname dst) "link-target"
    match runVerb "ln" ["-s", target, dst]
      Err e => fail "setup failed: \{e}"
      Ok (code, _, err) =>
        if code /= 0 then
          fail "setup failed: \{err}"
        else
          expectAll [
            expectEqual
              (Err "EEXIST: \{dst}: already exists")
              (text (copyTree src dst)),
            expectEqual
              (Err "EEXIST: \{dst}/: already exists")
              (text (copyTree src "\{dst}/")),
            expectEqual
              (Err "EEXIST: \{dst}//: already exists")
              (text (copyTree src "\{dst}//")),
            expectFalse (fileExists target),
          ])

test "copyTree accepts a dst with a trailing slash" = withSourceTree (src dst =>
  let outcome = do
    () <- mapErr display (copyTree src "\{dst}/")
    entries dst
  expectEqual (Ok treeEntries) outcome)

test "copyTree of a missing src is an Err naming it and creates no dst" = withSourceTree
  (src dst =>
    let missing = join src "absent"
    expectAll [
      expectEqual
        (Err "ENOENT: \{missing}: No such file or directory")
        (text (copyTree missing dst)),
      expectFalse (fileExists dst),
    ])

test "copyTree of a file src is not a directory and creates no dst" = withSourceTree
  (src dst =>
    let file = join src "a.txt"
    expectAll [
      expectEqual
        (Err "ENOTDIR: \{file}: not a directory")
        (text (copyTree file dst)),
      expectFalse (fileExists dst),
    ])

test "copyTree creates the missing parents of dst" = withSourceTree (src dst =>
  let nested = join dst "p/q/copy"
  let outcome = do
    () <- mapErr display (copyTree src nested)
    entries nested
  expectEqual (Ok treeEntries) outcome)

test "copyTree into a directory inside src copies src as it was" = withSourceTree
  (src _ =>
    let inside = join src "copy"
    let outcome = do
      before <- contents src
      () <- mapErr display (copyTree src inside)
      after <- contents inside
      Ok (before, after)
    expectOkThen ((before, after) => expectEqual before after) outcome)

-- A path holding a NUL is refused with `EINVAL` by every path-taking builtin,
-- before any grant is judged and before any system call, so none of them acts
-- on the prefix the system call would stop at.  The scratch directory holds a
-- file `a` and a directory `d`; the paths below name them (or a name that must
-- stay absent) followed by a NUL and more text.
nulPath : String -> String -> String
nulPath dir name = join dir (name ++ "\0x")

nulSetup : String -> <FileWrite> Result String Unit
nulSetup dir = do
  () <- writeFile (join dir "a") "keep"
  makeDir (join dir "d")

nulFixture : (String -> <Exec, IO, FileRead, FileWrite> Expectation) ->
  <Exec, IO, FileRead, FileWrite> Expectation
nulFixture body = withBuilt nulSetup body

-- Nothing the refused calls could have made exists, and `a` is as it was.
nulUntouched : String -> <FileRead> Expectation
nulUntouched dir = expectAll [
  expectEqual (Ok "keep") (readFile (join dir "a")),
  expectEqual (Ok ["a", "d"]) (map sort (listDir dir)),
]

-- One refused call on `name`'s path, then the check that nothing it could have
-- made exists.
nulRefuses : (String -> <Exec, IO, FileRead, FileWrite> Result String a) ->
  String ->
  String ->
  <Exec, IO, FileRead, FileWrite> Expectation
nulRefuses call dir name = expectAll [
  expectEqual "EINVAL" (codeOf (call (nulPath dir name))),
  nulUntouched dir,
]

test "readFile refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses readFile dir "a")

test "readFileBytes refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses readFileBytes dir "a")

test "hashFile refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses hashFile dir "a")

test "canonicalizePath refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses canonicalizePath dir "a")

test "statFile refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses statFile dir "a")

test "fileMode refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses fileMode dir "a")

test "listDir refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses listDir dir "d")

test "fsync refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses fsync dir "a")

test "fileExists answers False for a path holding a NUL" = nulFixture
  (dir => expectAll [
    expectFalse (fileExists (nulPath dir "a")),
    expectFalse (fileExists (nulPath dir "d")),
    nulUntouched dir,
  ])

test "writeFile refuses a path holding a NUL" = nulFixture (dir => expectAll [
  expectEqual "EINVAL" (codeOf (writeFile (nulPath dir "w") "v")),
  expectEqual "EINVAL" (codeOf (writeFile (nulPath dir "a") "v")),
  nulUntouched dir,
])

test "appendFile refuses a path holding a NUL" = nulFixture (dir => expectAll [
  expectEqual "EINVAL" (codeOf (appendFile (nulPath dir "w") "v")),
  expectEqual "EINVAL" (codeOf (appendFile (nulPath dir "a") "v")),
  nulUntouched dir,
])

test "appendFileExceptStdout refuses a path holding a NUL" = nulFixture
  (dir => expectAll [
    expectEqual
      "EINVAL"
      (codeOf (appendFileExceptStdout (nulPath dir "w") "v")),
    nulUntouched dir,
  ])

test "writeFileBytes refuses a path holding a NUL" = nulFixture
  (dir => expectAll [
    expectEqual "EINVAL" (codeOf (writeFileBytes (nulPath dir "w") [|1, 2|])),
    expectEqual "EINVAL" (codeOf (writeFileBytes (nulPath dir "a") [|1, 2|])),
    nulUntouched dir,
  ])

test "writeFileMode refuses a path holding a NUL" = nulFixture
  (dir => expectAll [
    expectEqual
      "EINVAL"
      (codeOf (writeFileMode (nulPath dir "w") ownerOnlyMode "v")),
    nulUntouched dir,
  ])

test "makeDir refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses makeDir dir "m")

test "removeFile refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses removeFile dir "a")

test "removeDir refuses a path holding a NUL" =
  nulFixture (dir => nulRefuses removeDir dir "d")

test "rename refuses a path holding a NUL, as source or as destination" = nulFixture
  (dir => expectAll [
    expectEqual "EINVAL" (codeOf (rename (nulPath dir "a") (join dir "c"))),
    expectEqual "EINVAL" (codeOf (rename (join dir "a") (nulPath dir "c"))),
    nulUntouched dir,
  ])

-- The kind a stream opener's error carries, `"Ok"` for a success.
openKind : Result IoError a -> String
openKind (Ok _) = "Ok"
openKind (Err e) = debug e.kind

test "openReader refuses a path holding a NUL" = nulFixture (dir => expectAll [
  expectEqual "InvalidInput" (openKind (F.openReader (nulPath dir "a"))),
  expectEqual "InvalidInput" (openKind (F.openReader (nulPath dir "w"))),
  nulUntouched dir,
])

test "openWriter refuses a path holding a NUL" = nulFixture (dir => expectAll [
  expectEqual "InvalidInput" (openKind (F.openWriter (nulPath dir "w"))),
  expectEqual "InvalidInput" (openKind (F.openWriter (nulPath dir "a"))),
  nulUntouched dir,
])

test "copyFile refuses a path holding a NUL, as source or as destination" = nulFixture
  (dir => expectAll [
    expectEqual "EINVAL" (ioCode (copyFile (nulPath dir "a") (join dir "c"))),
    expectEqual "EINVAL" (ioCode (copyFile (join dir "a") (nulPath dir "w"))),
    nulUntouched dir,
  ])

-- # findProgram

test "findProgram finds sh as an absolute path to a regular file" =
  match findProgram "sh"
    None => fail "sh is not on PATH"
    Some found => expectAll [
      expectTrue (startsWith "/" found),
      expectTrue (endsWith "/sh" found),
      expectEqual (Ok True) (isFile found),
    ]

test "findProgram answers None for a name no PATH directory holds" = expectAll [
  expectEqual None (findProgram "no-such-program-fs-test"),
  expectEqual None (findProgram ""),
]

test "findProgram returns an absolute name as given when it names a program" = expectAll
  [
    expectEqual (Some "/bin/sh") (findProgram "/bin/sh"),
    expectEqual None (findProgram "/bin/no-such-program-fs-test"),
    expectEqual None (findProgram "/bin"),
  ]

-- Enough `..` to reach the root from any directory a test runs in: the root's
-- parent is the root.
upToRoot : String
upToRoot = repeat 64 "../"

test "findProgram takes a relative name with a slash from the current directory" =
  match currentDir ()
    Err e => fail "currentDir failed: \{e}"
    Ok here => expectAll [
      expectEqual
        (Some (join here (upToRoot ++ "bin/sh")))
        (findProgram (upToRoot ++ "bin/sh")),
      expectEqual
        None
        (findProgram (upToRoot ++ "bin/no-such-program-fs-test")),
      expectEqual None (findProgram "./no-such-program-fs-test"),
    ]

test "findProgram needs an execute permission bit" = withScratchDir (dir =>
  let runnable = join dir "runnable"
  let plain = join dir "plain"
  match (writeFileMode runnable 493 "#!/bin/sh\n", writeFileMode plain 420 "x")
    (Ok _, Ok _) =>
      expectEqual
        (Some runnable, None)
        (findProgram runnable, findProgram plain)
    _ => fail "could not write the fixtures")

-- # entryKind

test "entryKind of a character device is SpecialFile" =
  expectEqual (Ok SpecialFile) (entryKind "/dev/null")

test "entryKind of a named pipe is SpecialFile" = withScratchDir (dir =>
  let pipe = join dir "pipe"
  match runVerb "mkfifo" [pipe]
    Ok (0, _, _) => expectEqual (Ok SpecialFile) (text (entryKind pipe))
    other => fail "mkfifo failed: \{debug other}")

-- A pipe reports no size, so a read sized by one would come back empty.
pipedText : String -> String -> <Exec "sh"> Result String String
pipedText pipe text =
  match runVerb "sh" ["-c", "printf '%s' \"$2\" > \"$1\" &", "sh", pipe, text]
    Ok (0, _, _) => Ok text
    other => Err "the writer did not start: \{debug other}"

test "readFile and readFileBytes of a named pipe read what was written to it" = withScratchDir
  (dir =>
    let pipe = join dir "pipe"
    let long = stringConcat (map (n => "line \{n}\n") [1..=3000])
    match runVerb "mkfifo" [pipe]
      Ok (0, _, _) => expectAll [
        expectEqual
          (Ok "three words here")
          (andThen (pipedText pipe "three words here") (_ => readFile pipe)),
        expectEqual
          (Ok long)
          (andThen (pipedText pipe long) (_ => readFile pipe)),
        expectEqual
          (Ok [|0x61, 0x62, 0x63|])
          (andThen (pipedText pipe "abc") (_ => readFileBytes pipe)),
        expectEqual (Ok "") (andThen (pipedText pipe "") (_ => readFile pipe)),
      ]
      other => fail "mkfifo failed: \{debug other}")

-- Here and not with the other `file.sameContent` tests, which start no
-- subprocess and so also run where one is refused.
test "sameContent of a named pipe is an InvalidInput Err and does not block" = withScratchDir
  (dir =>
    let pipe = join dir "pipe"
    let path = join dir "a.bin"
    match (writeFileBytes path [||], runVerb "mkfifo" [pipe])
      (Ok _, Ok (0, _, _)) =>
        expectEqual
          (Err (newAt pipe InvalidInput "Not a regular file"))
          (F.sameContent path pipe)
      other => fail "setup failed: \{debug other}")

test "replaceDurably keeps the permission bits of the file it replaces" = withScratchDir
  (dir =>
    let target = join dir "kept"
    match writeFileMode target 420 "v1"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual (Ok ()) (replaceDurably (join dir "kept.tmp") target "v2"),
        expectEqual (Ok "v2") (readFile target),
        expectEqual (Ok 420) (fileMode target),
      ])

test "replaceDurably does not carry the set-user-ID bit over" = withScratchDir
  (dir =>
    let target = join dir "setuid"
    match (writeFileMode target 420 "v1", setFileMode target 2541)
      (Ok _, Ok _) => expectAll [
        expectEqual
          (Ok ())
          (replaceDurably (join dir "setuid.tmp") target "v2"),
        expectEqual (Ok 493) (fileMode target),
      ]
      other => fail "setup failed: \{debug other}")

test "replaceDurablyBytes writes bytes that are not UTF-8 and keeps the mode" = withScratchDir
  (dir =>
    let target = join dir "bytes"
    let payload = [|0, 10, 195, 40, 254, 255|]
    match writeFileMode target 420 "v1"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual
          (Ok ())
          (replaceDurablyBytes
            (join dir "bytes.tmp")
            target
            (B.fromArrayAssumeByteDomain payload)),
        expectEqual (Ok payload) (readFileBytes target),
        expectEqual (Ok 420) (fileMode target),
        expectFalse (fileExists (join dir "bytes.tmp")),
      ])

test "replaceDurablyBytes does not widen a leftover staged file" = withScratchDir
  (dir =>
    let target = join dir "narrow"
    let staged = join dir "narrow.tmp"
    match writeFileMode staged 511 "left over"
      Err e => fail "setup failed: \{e}"
      Ok _ => expectAll [
        expectEqual
          (Ok ())
          (replaceDurablyBytes
            staged
            target
            (B.fromArrayAssumeByteDomain [|1, 2|])),
        expectEqual (Ok [|1, 2|]) (readFileBytes target),
        expectEqual (Ok ownerOnlyMode) (fileMode target),
      ])

test "replaceDurably creates a new file at the owner-only mode" = withScratchDir
  (dir =>
    let target = join dir "new"
    expectAll [
      expectEqual (Ok ()) (replaceDurably (join dir "new.tmp") target "v1"),
      expectEqual (Ok "v1") (readFile target),
      expectEqual (Ok ownerOnlyMode) (fileMode target),
    ])

-- # walkTree

-- `tree/`, a directory holding `file.txt`, `dir/inner.txt`, `lnfile` (a link to
-- the file), `lndir` (a link to the directory), `dangling` (a link to nothing)
-- and `dir/up` (a link to its own parent).
buildTreeKinds : String -> <Exec, IO, FileRead, FileWrite> Result String Unit
buildTreeKinds root = do
  () <- mapErr display (makeDirAll (join root "tree/dir"))
  () <- writeFile (join root "tree/file.txt") "x"
  () <- writeFile (join root "tree/dir/inner.txt") "i"
  _ <- runVerb "ln" ["-s", "file.txt", join root "tree/lnfile"]
  _ <- runVerb "ln" ["-s", "dir", join root "tree/lndir"]
  _ <- runVerb "ln" ["-s", "nowhere", join root "tree/dangling"]
  _ <- runVerb "ln" ["-s", "..", join root "tree/dir/up"]
  Ok ()

withTreeKinds : (String -> <Exec, IO, FileRead, FileWrite> Expectation) ->
  <Exec, IO, FileRead, FileWrite> Expectation
withTreeKinds check = withBuilt buildTreeKinds check

test "walkTree lists each entry with its kind, a link never followed" = withTreeKinds
  (dir =>
    let root = join dir "tree"
    expectEqual
      (
        [
          (join root "dangling", SymbolicLink),
          (join root "dir", Directory),
          (join root "dir/inner.txt", RegularFile),
          (join root "dir/up", SymbolicLink),
          (join root "file.txt", RegularFile),
          (join root "lndir", SymbolicLink),
          (join root "lnfile", SymbolicLink),
        ],
        [],
      )
      (walkTree (_ => True) root))

test "walkTree lists the files in the order walkFilesLenient does" = withGlobTree
  (dir =>
    let (entries, problems) = walkTree (_ => True) dir
    let files = map fst (filter ((_, kind) => kind == RegularFile) entries)
    expectAll [
      expectEqual (fst (walkFilesLenient dir)) files,
      expectEqual [] problems,
      expectEqual
        (rooted dir [
          "a.txt", "empty", "empty/inner", "m.mdk", "sub", "sub/b.txt",
          "sub/deep", "sub/deep/d.mdk", "sub/x.mdk", "zed", "zed/e.txt"
        ])
        (map fst entries),
    ])

test "walkTree asks a predicate that reads once for each entry it reaches" = withGlobTree
  (dir =>
    let asked = Ref []
    let (entries, problems) = walkTree (path => not (holdsX asked path)) dir
    expectEqual
      (
        rooted dir [
          "a.txt", "empty", "empty/inner", "m.mdk", "zed", "zed/e.txt"
        ],
        [],
        rooted dir [
          "a.txt", "empty", "empty/inner", "m.mdk", "sub", "zed", "zed/e.txt"
        ],
      )
      (map fst entries, problems, sort !asked))

test "walkTree sorts a name that sorts before the slash ahead of the directory" = withScratchDir
  (dir => match buildTricky dir
    Err e => fail "setup failed: \{e}"
    Ok _ =>
      expectEqual
        (rooted dir ["a b", "a-d", "a.c", "a", "a/x"])
        (map fst (fst (walkTree (_ => True) dir))))

test "walkTree does not enter a directory keep refuses" = withTreeKinds (dir =>
  let root = join dir "tree"
  let dirPath = join root "dir"
  expectEqual
    (
      [
        (join root "dangling", SymbolicLink),
        (join root "file.txt", RegularFile),
        (join root "lndir", SymbolicLink),
        (join root "lnfile", SymbolicLink),
      ],
      [],
    )
    (walkTree (/= dirPath) root))

test "walkTree reports no problem for a dangling link, kept or refused" = withTreeKinds
  (dir =>
    let root = join dir "tree"
    let broken = join root "dangling"
    expectAll [
      expectEqual [] (snd (walkTree (/= broken) root)),
      expectEqual [] (snd (walkTree (_ => True) root)),
    ])

test "walkTree never tests the root" = withTreeKinds (dir =>
  let root = join dir "tree"
  let only = join root "file.txt"
  expectEqual [only] (map fst (fst (walkTree (== only) root))))

test "walkTree of a missing root is no entries and one problem naming the root" = withScratchDir
  (dir =>
    let root = join dir "absent"
    match walkTree (_ => True) root
      ([], [problem]) => expectAll [
        expectEqual (Some root) problem.subject,
        expectEqual NotFound problem.kind,
        expectEqual "ENOENT" problem.code,
        expectEqual "No such file or directory" problem.message,
      ]
      other => fail "unexpected: \{debug other}")

test "walkTree keeps a path that holds a colon and a space intact" = withScratchDir
  (dir =>
    let sub = join dir "x: y"
    match makeDirAll sub
      Err e => fail "setup failed: \{e}"
      Ok _ => match writeFile (join sub "a: b.txt") "t"
        Err e => fail "setup failed: \{e}"
        Ok _ =>
          expectEqual
            (
              [(sub, Directory), (join sub "a: b.txt", RegularFile)],
              [],
            )
            (walkTree (_ => True) dir))

-- A directory with no permission bits is unreadable, except for root, which
-- ignores the mode, so the test passes without asserting when it runs as root.
test "walkTree lists a directory it cannot read and reports it" = withScratchDir
  (dir =>
    let sub = join dir "closed"
    match (
      makeDirAll sub,
      runVerb "chmod" ["000", sub],
      runVerb "id" ["-u"],
    )
      (Ok _, Ok _, Ok (0, uid, _)) =>
        let result =
          if uid == "0\n" then
            pass
          else match walkTree (_ => True) dir
            ([(path, Directory)], [problem]) => expectAll [
              expectEqual sub path,
              expectEqual (Some sub) problem.subject,
              expectEqual PermissionDenied problem.kind,
              expectEqual "EACCES" problem.code,
            ]
            other => fail "unexpected: \{debug other}"
        match runVerb "chmod" ["755", sub]
          Ok _ => result
          Err e => fail "cleanup failed: \{e}"
      _ => fail "setup failed")

test "walkTree names an entry whose name is not UTF-8 as InvalidData and goes on" = withByteNamedFile
  (dir =>
    let bad = join dir "\u{fffd}"
    expectEqual
      (
        [(join dir "ok.txt", RegularFile)],
        [
          IoError {
            kind = InvalidData,
            code = "EILSEQ",
            subject = Some bad,
            message = "the name of this entry is not UTF-8, so no path names it",
          },
        ],
      )
      (walkTree (_ => True) dir))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("file") "F"))
(DUse false (UseGroup ("fs") ((mem "FileKind" true) (mem "copyFile" false) (mem "copyTree" false) (mem "editFile" false) (mem "entryKind" false) (mem "errCode" false) (mem "findProgram" false) (mem "fixtureFilesIn" false) (mem "glob" false) (mem "isDir" false) (mem "isFile" false) (mem "makeDirAll" false) (mem "makeDirAllDurably" false) (mem "readLines" false) (mem "replaceDurably" false) (mem "replaceDurablyBytes" false) (mem "stat" false) (mem "walkDir" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "walkFilesLenientSkipping" false) (mem "walkFilesSkipping" false) (mem "walkTree" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" true) (mem "Kind" true) (mem "fromHostTextAt" false) (mem "newAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "drop" false) (mem "endsWith" false) (mem "repeat" false) (mem "startsWith" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false) (mem "join" false) (mem "matchGlob" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectErrContains" false) (mem "expectFalse" false) (mem "expectOkThen" false) (mem "expectTrue" false) (mem "fail" false) (mem "pass" false))))
(DUse false (UseGroup ("io") ((mem "ownerOnlyMode" false) (mem "runVerb" false))))
(DUse false (UseGroup ("test_process") ((mem "makeSymlink" false) (mem "scratchDir" false) (mem "withScratchDir" false))))
(DTest false "readFile of a file that is not UTF-8 is an Err naming readFileBytes" (EMatch (EApp (EVar "scratchDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no scratch directory: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "not-utf8.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid UTF-8 (use readFileBytes for raw bytes)")))) (EApp (EVar "readFile") (EVar "path"))))))))))
(DTest false "a dangling link names an entry and a trailing slash requires a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "link")))) (DoExpr (EMatch (EApp (EApp (EVar "makeSymlink") (ELit (LString "missing"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "pathEntryExists") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EBinOp "++" (EVar "link") (ELit (LString "/"))))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EBinOp "++" (EVar "link") (ELit (LString "/."))))) (EApp (EVar "expectTrue") (EApp (EVar "pathEntryExists") (EBinOp "++" (EVar "dir") (ELit (LString "/"))))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EBinOp "++" (EVar "link") (ELit (LString "\0"))))))))))))))
(DTest false "rename refuses a link and renameLink moves one" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "link")))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "moved")))) (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt")))) (DoLet false false (PVar "prepared") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "text")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "makeSymlink") (ELit (LString "file.txt"))) (EVar "link"))))))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTCAPABLE: ")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a symbolic link, which rename does not move; renameLink moves one")))) (EApp (EApp (EVar "rename") (EVar "link")) (EVar "moved"))) (EApp (EVar "expectTrue") (EApp (EVar "pathEntryExists") (EVar "link"))) (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "EINVAL: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))) (EApp (EApp (EVar "renameLink") (EVar "file")) (EVar "moved"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "renameLink") (EVar "link")) (EVar "moved"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "file.txt")))) (EApp (EVar "readLink") (EVar "moved"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "rename") (EVar "file")) (EVar "moved"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "moved"))))))))))))
(DTest false "readLines drops one final newline and the carriage return of each line" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false true (PVar "linesOf") (ELam ((PVar "text")) (ELet false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "lines.txt"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "readLines") (EVar "path")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "linesOf") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString ""))))) (EApp (EVar "linesOf") (ELit (LString "\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a"))))) (EApp (EVar "linesOf") (ELit (LString "a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (EApp (EVar "linesOf") (ELit (LString "a\nb\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (EApp (EVar "linesOf") (ELit (LString "a\r\nb\r\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "")) (ELit (LString "b")) (ELit (LString ""))))) (EApp (EVar "linesOf") (ELit (LString "a\n\nb\n\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString ""))))) (EApp (EVar "linesOf") (ELit (LString "a\n\r")))))))))))
(DTypeSig false "codeOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "codeOf" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "codeOf" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "ioCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "ioCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "ioCode" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "code"))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "text" ((PVar "result")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "result")))
(DTypeSig false "lenientText" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lenientText" ((PTuple (PVar "files") (PVar "errors"))) (ETuple (EVar "files") (EApp (EApp (EVar "map") (EVar "toHostText")) (EVar "errors"))))
(DTypeSig false "namePath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namePath" ((PVar "path") (PVar "e")) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (EVar "path")) (EVar "e"))))
(DTypeSig false "readUnderCfg" (TyFun (TyCon "String") (TyEffect ((atom "FileRead" "cfg/*")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readUnderCfg" ((PVar "name")) (EApp (EVar "readFile") (EBinOp "++" (ELit (LString "cfg/")) (EVar "name"))))
(DTypeSig false "buildErrorFixtures" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildErrorFixtures" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "f.txt")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "bad.bin")))) (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "full/inner")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))
(DTest false "file externs open an Err with the errno token of the failure" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildErrorFixtures") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EISDIR"))) (EApp (EVar "codeOf") (EApp (EVar "readFile") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EILSEQ"))) (EApp (EVar "codeOf") (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "bad.bin")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "codeOf") (EApp (EVar "makeDir") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOTEMPTY"))) (EApp (EVar "codeOf") (EApp (EVar "removeDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "full")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOTDIR"))) (EApp (EVar "codeOf") (EApp (EVar "listDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOTCAPABLE"))) (EApp (EVar "codeOf") (EApp (EVar "readUnderCfg") (ELit (LString "../f.txt"))))))))))))
(DTest false "makeDirAll of a directory that exists is Ok" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAll") (EVar "dir"))))))
(DTypeSig false "buildMkdirFixtures" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildMkdirFixtures" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "adir")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "nowhere")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt"))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tofile")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "adir"))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "todir")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))
(DTypeSig false "withBuilt" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation")))))
(DFunDef false "withBuilt" ((PVar "build") (PVar "check")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "build") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the fixtures: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "check") (EVar "dir")))))))
(DTypeSig false "withMkdirFixtures" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withMkdirFixtures" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildMkdirFixtures")) (EVar "check")))
(DTest false "makeDirAll of a regular file is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt")))))))))
(DTest false "makeDirAll of a dangling link is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))))))))
(DTest false "makeDirAll of a link to a file is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile")))))))))
(DTest false "makeDirAll of a link to a directory is Ok" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "todir"))))))))
(DTest false "makeDirAll of an existing directory named with a trailing slash is Ok" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "adir/"))))))))
(DTest false "makeDirAll of a new nested path is Ok and creates it" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "nested") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "n1/n2/n3")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Ok") (EVar "True")))) (ETuple (EApp (EVar "makeDirAll") (EVar "nested")) (EApp (EVar "isDir") (EVar "nested")))))))))
(DTest false "makeDirAll of a path below a regular file is an ENOTDIR Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt/sub"))))) (ELit (LString ": Not a directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt/sub")))))))))
(DTest false "makeDirAll of a path below a dangling link is an ENOENT Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x/y")))))))))))
(DTest false "makeDirAllDurably of a dangling link is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))))))))
(DTest false "makeDirAllDurably of a regular file is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt")))))))))
(DTest false "makeDirAllDurably of a link to a file is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile")))))))))
(DTest false "makeDirAllDurably of /dev/null is an EEXIST Err" (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (ELit (LString "/dev/null"))))))
(DTest false "makeDirAllDurably below a dangling link is the ENOENT Err of makeDirAll" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x"))))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x")))))))))))
(DTest false "makeDirAllDurably two levels below a dangling link is the ENOENT Err of makeDirAll" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x/y")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x/y"))))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x/y")))))))))))
(DTest false "makeDirAllDurably of an existing directory is Ok" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "adir"))))))))
(DTest false "makeDirAllDurably of a link to a directory is Ok" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "todir"))))))))
(DTest false "makeDirAllDurably of a new nested path is Ok and creates it" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "nested") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "n1/n2/n3")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Ok") (EVar "True")))) (ETuple (EApp (EVar "makeDirAllDurably") (EVar "nested")) (EApp (EVar "isDir") (EVar "nested")))))))))
(DTest false "makeDirAllDurably below a regular file is the ENOTDIR Err of makeDirAll" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt/sub"))))) (ELit (LString ": Not a directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt/sub")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile/x/y"))))) (ELit (LString ": Not a directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile/x/y")))))))))))
(DTypeSig false "buildTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/deep")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/c.txt")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/deep/d.txt")))) (ELit (LString "d")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed/e.txt")))) (ELit (LString "e")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed/f.txt")))) (ELit (LString "f")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "g.txt")))) (ELit (LString "g")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))))))))))))))))))
(DTypeSig false "expectedWalk" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "expectedWalk" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listDir") (EVar "dir"))) (ELam ((PVar "names")) (EApp (EApp (EVar "expectedEntries") (EVar "dir")) (EVar "names")))))
(DTypeSig false "expectedEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "expectedEntries" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "expectedEntries" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "isDir") (EVar "full"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "False")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EApp (EVar "expectedEntries") (EVar "dir")) (EVar "rest")))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "expectedWalk") (EVar "full"))) (ELam ((PVar "sub")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectedEntries") (EVar "dir")) (EVar "rest"))) (ELam ((PVar "tail")) (EApp (EVar "Ok") (EBinOp "::" (EVar "full") (EBinOp "++" (EVar "sub") (EVar "tail")))))))))))))
(DTypeSig false "walkOrderCheck" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "walkOrderCheck" ((PVar "dir")) (EMatch (EApp (EVar "buildTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the tree: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "walkDir") (EVar "dir")) (EApp (EVar "expectedWalk") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "got")) (PCon "Ok" (PVar "want"))) () (EApp (EApp (EVar "expectEqual") (EVar "want")) (EVar "got"))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "walkDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "the reference walk failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))
(DTest false "walkDir lists a nested tree in document order, each directory before its contents" (EApp (EVar "withScratchDir") (EVar "walkOrderCheck")))
(DTypeSig false "writeEmptyFiles" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeEmptyFiles" ((PVar "dir") (PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "f")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (ELit (LString ""))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "writeEmptyFiles") (EVar "dir")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildWide" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "buildWide" ((PVar "root") (PVar "dirs0") (PVar "files")) (ELetGroup ((lgb "go" (clause ((PVar "dirs")) (EIf (EBinOp "==" (EVar "dirs") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "join") (EVar "root")) (EBinOp "++" (EBinOp "++" (ELit (LString "d")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "dirs")))) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeEmptyFiles") (EVar "dir")) (EVar "files")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "go") (EBinOp "-" (EVar "dirs") (ELit (LInt 1)))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "dirs0"))))
(DTypeSig false "wideCheck" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))))
(DFunDef false "wideCheck" ((PVar "count") (PVar "walk") (PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "buildWide") (EVar "dir")) (ELit (LInt 30))) (ELit (LInt 1000))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the tree: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "count"))) (EApp (EApp (EVar "map") (EVar "length")) (EApp (EVar "walk") (EVar "dir")))))))
(DTest false "walkDir returns every entry of a tree of 30030 entries" (EApp (EVar "withScratchDir") (EApp (EApp (EVar "wideCheck") (ELit (LInt 30030))) (EVar "walkDir"))))
(DTypeSig false "fileState" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Float"))))))
(DFunDef false "fileState" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "stat") (EVar "path")))) (ELam ((PVar "st")) (EApp (EVar "Ok") (ETuple (EVar "text") (EFieldAccess (EVar "st") "mtime"))))))))
(DTypeSig false "editOutcome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyTuple (TyCon "String") (TyCon "Float")) (TyTuple (TyCon "String") (TyCon "Float")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))
(DFunDef false "editOutcome" ((PVar "dir") (PVar "before") (PVar "edit")) (ELet false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target.txt"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "before"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileState") (EVar "path"))) (ELam ((PVar "s0")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "sleep"))) (EListLit (ELit (LString "1.1"))))) (ELam (PWild) (ELet false (PVar "r") (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "edit")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileState") (EVar "path"))) (ELam ((PVar "s1")) (EApp (EVar "Ok") (ETuple (EVar "s0") (EVar "s1") (EVar "r"))))))))))))))))
(DTest false "editFile on an Err from the function writes nothing and is InvalidData about the path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "editOutcome") (EVar "dir")) (ELit (LString "abc"))) (ELam (PWild) (EApp (EVar "Err") (ELit (LString "nope"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "s0") (PVar "s1") (PVar "r"))) () (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EVar "s0") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": nope")))))) (ETuple (EVar "s1") (EApp (EApp (EVar "mapErr") (EVar "display")) (EVar "r")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ETuple (EVar "InvalidData") (EApp (EVar "Some") (EVar "path")) (ELit (LString "nope"))))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "subject") (EFieldAccess (EVar "e") "message")))) (EVar "r"))))))))))))
(DTest false "editFile names the path in front of the function's own text, whatever it begins with" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "editOutcome") (EVar "dir")) (ELit (LString "abc"))) (ELam (PWild) (EApp (EVar "Err") (ELit (LString "ERROR: parse failed"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "s0") (PVar "s1") (PVar "r"))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "s0") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target.txt"))))) (ELit (LString ": ERROR: parse failed")))))) (ETuple (EVar "s1") (EApp (EApp (EVar "mapErr") (EVar "display")) (EVar "r")))))))))
(DTest false "editFile with an Ok that changes nothing leaves text and mtime alone" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "editOutcome") (EVar "dir")) (ELit (LString "abc"))) (EVar "Ok")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "s0") (PVar "s1") (PVar "r"))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "s0") (EApp (EVar "Ok") (ELit LUnit)))) (ETuple (EVar "s1") (EVar "r"))))))))
(DTest false "editFile writes when the text changes" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "editOutcome") (EVar "dir")) (ELit (LString "abc"))) (ELam ((PVar "s")) (EApp (EVar "Ok") (EBinOp "++" (EVar "s") (ELit (LString "d")))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PTuple (PVar "t0") (PVar "m0")) (PTuple (PVar "t1") (PVar "m1")) (PVar "r"))) () (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "abc")) (ELit (LString "abcd")) (EVar "True") (EApp (EVar "Ok") (ELit LUnit)))) (ETuple (EVar "t0") (EVar "t1") (EBinOp ">" (EVar "m1") (EVar "m0")) (EVar "r"))))))))
(DTest false "editFile runs a function that reads another file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target.txt")))) (DoLet false false (PVar "other") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "other.txt")))) (DoLet false true (PVar "appendOther") (ELam ((PVar "text")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "text") (EVar "$sec$s")))) (EApp (EVar "readFile") (EVar "other"))))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "abc")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "other")) (ELit (LString "def")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "appendOther")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "readFile") (EVar "path"))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "abcdef")))) (EVar "outcome")))))))
(DTest false "editFile of a file that is not UTF-8 names the path once" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "not-utf8.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFile") (EVar "path")))) (EApp (EVar "text") (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "Ok")))))))))))
(DTest false "editFile on a write failure names the path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "readonly.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "abc"))) (EApp (EApp (EVar "runVerb") (ELit (LString "chmod"))) (EListLit (ELit (LString "444")) (EVar "path"))) (EApp (EApp (EVar "runVerb") (ELit (LString "id"))) (EListLit (ELit (LString "-u"))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "uid") PWild))) () (EIf (EBinOp "==" (EVar "uid") (ELit (LString "0\n"))) (EVar "pass") (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": ")))) (EApp (EVar "text") (EApp (EApp (EVar "editFile") (EVar "path")) (ELam (PWild) (EApp (EVar "Ok") (ELit (LString "x"))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "editFile on a missing file is an Err naming the path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectErrContains") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent.txt")))) (EApp (EVar "text") (EApp (EApp (EVar "editFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent.txt")))) (EVar "Ok")))))))
(DTypeSig false "buildGlobTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildGlobTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/deep")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "empty/inner")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed/e.txt")))) (ELit (LString "e")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/deep/d.mdk")))) (ELit (LString "d")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/x.mdk")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "m.mdk")))) (ELit (LString "m")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))))))))))))))))))
(DTypeSig false "withGlobTree" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withGlobTree" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildGlobTree")) (EVar "check")))
(DTypeSig false "rooted" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rooted" ((PVar "dir") (PVar "names")) (EApp (EApp (EVar "map") (EApp (EVar "join") (EVar "dir"))) (EVar "names")))
(DTest false "walkFiles lists only files, in sorted order" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")) (ELit (LString "sub/b.txt")) (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")) (ELit (LString "zed/e.txt")))))) (EApp (EVar "walkFiles") (EVar "dir"))))))
(DTest false "walkFiles of a directory with no files is Ok []" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "walkFiles") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "empty"))))))))
(DTest false "walkFiles of a missing root is an Err naming the root and the host's message" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": ")))) (EApp (EVar "walkFiles") (EVar "root"))))))))
(DTypeSig false "withByteNamedFile" (TyFun (TyFun (TyCon "String") (TyEffect ((atom "Exec" "sh") "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ((atom "Exec" "sh") "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withByteNamedFile" ((PVar "check")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "script") (ELit (LString "printf x > \"$1/$(printf '\\377')\"; printf y > \"$1/ok.txt\""))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "check") (EVar "dir"))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "rm -f \"$1\"/*")) (ELit (LString "sh")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "result")) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "cleanup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString ""))))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "a walk names an entry whose name is not UTF-8 as such, and the lenient walk goes on past it" (EApp (EVar "withByteNamedFile") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "�"))))) (ELit (LString ": the name of this entry is not UTF-8, so no path names it")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "said"))) (EApp (EVar "text") (EApp (EVar "walkFiles") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "ok.txt")))) (EListLit (EVar "said")))) (EApp (EVar "lenientText") (EApp (EVar "walkFilesLenient") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidData"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "walkFiles") (EVar "dir")))))))))))
(DTest false "walkFilesSkipping of a missing root is an Err naming the root" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": ")))) (EApp (EApp (EVar "walkFilesSkipping") (ELam (PWild) (EVar "False"))) (EVar "root"))))))))
(DTest false "walkFilesSkipping does not enter a directory the predicate accepts" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")) (ELit (LString "zed/e.txt")))))) (EApp (EApp (EVar "walkFilesSkipping") (EApp (EVar "contains") (ELit (LString "/sub")))) (EVar "dir"))))))
(DTypeSig false "holdsX" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Bool")))))
(DFunDef false "holdsX" ((PVar "asked") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "asked"))))) (DoExpr (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "isFile") (EApp (EApp (EVar "join") (EVar "path")) (ELit (LString "x.mdk"))))))))
(DTest false "walkFilesSkipping asks a predicate that reads once for each directory it reaches" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "asked") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "walkFilesSkipping") (EApp (EVar "holdsX") (EVar "asked"))) (EVar "dir"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")) (ELit (LString "zed/e.txt"))))) (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "sub")) (ELit (LString "zed")))))) (ETuple (EVar "walked") (EApp (EVar "sort") (EUnOp "!" (EVar "asked"))))))))))
(DTest false "walkFilesLenientSkipping asks a predicate that reads once for each directory it reaches" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "asked") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "walkFilesLenientSkipping") (EApp (EVar "holdsX") (EVar "asked"))) (EVar "dir"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")) (ELit (LString "zed/e.txt")))) (EListLit)) (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "sub")) (ELit (LString "zed")))))) (ETuple (EVar "walked") (EApp (EVar "sort") (EUnOp "!" (EVar "asked"))))))))))
(DTest false "walkFilesSkipping never tests the root itself" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/b.txt")) (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")))))) (EApp (EApp (EVar "walkFilesSkipping") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "sub")))) (EVar "sub"))))))))
(DTest false "glob matches within one directory with *" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "m.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "*.mdk"))))))))
(DTest false "glob with ** crosses directories, zero included" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/**/*.mdk"))))))))
(DTest false "glob of a path without a wildcard names that file" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "m.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "m.mdk"))))))))
(DTest false "glob of a missing path without a wildcard is Ok []" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nope.mdk"))))))))
(DTest false "glob of a directory path without a wildcard is Ok []" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub"))))))))
(DTest false "glob under a missing prefix directory is an Err naming it" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ": ")))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "prefix")) (ELit (LString "*.mdk"))))))))))
(DTypeSig false "buildDangling" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildDangling" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dang/deep")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dang/top.txt")))) (ELit (LString "t")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "nowhere")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dang/deep/broken")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))
(DTypeSig false "withDangling" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withDangling" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildDangling")) (EVar "check")))
(DTest false "glob does not examine entries below the depth its pattern reaches" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/top.txt")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/*.txt"))))))))
(DTest false "glob with a ** segment walks the whole tree and meets the dangling link" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectErrContains") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep/broken: ")))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/**/*.txt"))))))))
(DTest false "walkDir names the entry it cannot examine" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectErrContains") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep/broken: ")))) (EApp (EVar "walkDir") (EVar "dir"))))))
(DTest false "walkDir of a missing root is an Err naming the root" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": ")))) (EApp (EVar "walkDir") (EVar "root"))))))))
(DTest false "walkFiles names the entry that failed" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectErrContains") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep/broken: ")))) (EApp (EVar "walkFiles") (EVar "dir"))))))
(DTest false "glob of two segments reaches exactly two levels" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/b.txt")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/*.txt"))))))))
(DTypeSig false "topFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "topFiles" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "topFiles" ((PCons (PVar "n") (PVar "rest"))) (EMatch (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "isFile") (EVar "n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "n") (EVar "$sec$s")))) (EApp (EVar "topFiles") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "topFiles") (EVar "rest")))))
(DTest false "glob with an empty prefix reads as the pattern does, without ./" (EMatch (EApp (EVar "listDir") (ELit (LString "."))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "listDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (EVar "sort")) (EApp (EVar "topFiles") (EVar "names")))) (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "glob") (ELit (LString "*"))))))))
(DTest false "walkFiles returns every file of a tree of 30030 entries" (EApp (EVar "withScratchDir") (EApp (EApp (EVar "wideCheck") (ELit (LInt 30000))) (EVar "walkFiles"))))
(DTest false "walkFiles orders by whole path when a name sorts before the slash" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildTricky") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a b")) (ELit (LString "a-d")) (ELit (LString "a.c")) (ELit (LString "a/x")))))) (EApp (EVar "walkFiles") (EVar "dir"))))))))
(DTypeSig false "buildTricky" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildTricky" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a/x")))) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a b")))) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a-d")))) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.c")))) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))
(DTypeSig false "buildDotTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildDotTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/objects")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/.hidden")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".venv/lib")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/inner")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/.dot")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "empty/nested")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".env")))) (ELit (LString "e")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.mdk")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/config")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/objects/x")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/.hidden/y")))) (ELit (LString "y")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".venv/lib/z.mdk")))) (ELit (LString "z")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/b.mdk")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/inner/c.mdk")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/inner/.hid")))) (ELit (LString "h")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/.dot/d.mdk")))) (ELit (LString "d")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "withDotTree" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withDotTree" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildDotTree")) (EVar "check")))
(DTypeSig false "everyCandidate" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "everyCandidate" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "walkDir") (EVar "root")))) (ELam ((PVar "paths")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EVar "$sec$s")))) (EApp (EVar "slashDirs") (EVar "paths"))))))
(DTypeSig false "slashDirs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slashDirs" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "slashDirs" ((PCons (PVar "p") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "isDir") (EVar "p")))) (ELam ((PVar "d")) (ELet false (PVar "marked") (EIf (EVar "d") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "/"))) (EVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "marked") (EVar "$sec$s")))) (EApp (EVar "slashDirs") (EVar "rest")))))))
(DTypeSig false "oracle" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "oracle" ((PVar "dir") (PVar "pattern")) (EApp (EApp (EVar "map") (ELam ((PVar "cs")) (EApp (EVar "sort") (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EApp (EVar "matchGlob") (EVar "pattern")) (EVar "c")) (EBinOp "==" (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "c")) (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "pattern")))))) (EVar "cs"))))) (EApp (EVar "everyCandidate") (EVar "dir"))))
(DTypeSig false "globAgrees" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyCon "String") (TyCon "Expectation"))))))
(DFunDef false "globAgrees" ((PVar "dir") (PVar "pattern")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "dir")) (EVar "pattern"))) (DoExpr (ETuple (EVar "pattern") (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "oracle") (EVar "dir")) (EVar "full"))) (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "glob") (EVar "full"))))))))
(DTest false "glob equals the unpruned matchGlob filter on every pattern" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (EApp (EVar "globAgrees") (EVar "dir"))) (EListLit (ELit (LString "**/*")) (ELit (LString "**/*.mdk")) (ELit (LString "*")) (ELit (LString ".git/**")) (ELit (LString "sub/*/")) (ELit (LString "**/")) (ELit (LString ".*/")) (ELit (LString ".git/**/")) (ELit (LString "**/.*")) (ELit (LString "sub/**/*.mdk")) (ELit (LString "**/x")) (ELit (LString ".venv/**/*.mdk")) (ELit (LString "*/config")) (ELit (LString "sub/*")) (ELit (LString "empty/**/"))))))))
(DTest false "glob with ** skips dot directories but reaches dotfiles" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "**/*")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".env")) (ELit (LString "a.mdk")) (ELit (LString "sub/b.mdk")) (ELit (LString "sub/inner/.hid")) (ELit (LString "sub/inner/c.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/*")))))) (ETuple (ELit (LString "**/*.mdk")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.mdk")) (ELit (LString "sub/b.mdk")) (ELit (LString "sub/inner/c.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/*.mdk")))))) (ETuple (ELit (LString "**/.*")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".env")) (ELit (LString "sub/inner/.hid")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/.*")))))) (ETuple (ELit (LString "**/x")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/x")))))) (ETuple (ELit (LString "sub/**/*.mdk")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/b.mdk")) (ELit (LString "sub/inner/c.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/**/*.mdk")))))))))))
(DTest false "glob with * matches dot names, and a literal dot directory is entered" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "*")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".env")) (ELit (LString "a.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "*")))))) (ETuple (ELit (LString ".git/**")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".git/config")) (ELit (LString ".git/objects/x")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".git/**")))))) (ETuple (ELit (LString "*/config")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".git/config")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "*/config")))))) (ETuple (ELit (LString ".venv/**/*.mdk")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".venv/lib/z.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".venv/**/*.mdk")))))))))))
(DTest false "glob with a trailing slash finds directories, written with the slash" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "sub/*/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/.dot/")) (ELit (LString "sub/inner/")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/*/")))))) (ETuple (ELit (LString "**/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "empty/")) (ELit (LString "empty/nested/")) (ELit (LString "sub/")) (ELit (LString "sub/inner/"))))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/")))))) (ETuple (ELit (LString ".*/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".git/")) (ELit (LString ".venv/")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".*/")))))) (ETuple (ELit (LString ".git/**/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".git/")) (ELit (LString ".git/objects/")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".git/**/")))))) (ETuple (ELit (LString "sub/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/")))))) (ETuple (ELit (LString "a.mdk/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.mdk/")))))))))))
(DTest false "glob of a trailing-slash pattern under a missing prefix is an Err" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ": ")))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "prefix")) (ELit (LString "*/"))))))))))
(DTest false "glob does not enter a dot directory its pattern cannot reach" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectOkThen") (ELam ((PTuple (PVar "code") PWild PWild)) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "code")))) (EApp (EApp (EVar "runVerb") (ELit (LString "mv"))) (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/.deep")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/top.txt")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/**/*.txt"))))))))))
(DTest false "writeFile to a full device is an Err" (EIf (EApp (EVar "fileExists") (ELit (LString "/dev/full"))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "No space left"))) (EApp (EApp (EVar "writeFile") (ELit (LString "/dev/full"))) (ELit (LString "hello")))) (EVar "pass")))
(DTest false "appendFile to a full device is an Err" (EIf (EApp (EVar "fileExists") (ELit (LString "/dev/full"))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "No space left"))) (EApp (EApp (EVar "appendFile") (ELit (LString "/dev/full"))) (ELit (LString "hello")))) (EVar "pass")))
(DTest false "writeFileBytes to a full device is an Err" (EIf (EApp (EVar "fileExists") (ELit (LString "/dev/full"))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "No space left"))) (EApp (EApp (EVar "writeFileBytes") (ELit (LString "/dev/full"))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EVar "pass")))
(DTypeSig false "copyBinaryAndAliases" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "copyBinaryAndAliases" ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "source")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "destination")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "hardlink")))) (DoLet false false (PVar "symlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "symlink")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 140000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "src")) (EVar "payload"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "src")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (EVar "src") (EVar "link")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") PWild (PVar "err")) () (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Err") (EVar "err")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "link")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (EVar "src") (EVar "symlink")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "symlinkCode") PWild (PVar "symlinkErr")) () (EIf (EBinOp "/=" (EVar "symlinkCode") (ELit (LInt 0))) (EApp (EVar "Err") (EVar "symlinkErr")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "symlink")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "src"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "dst"))) (ELam ((PVar "destination")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "link"))) (ELam ((PVar "linked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "symlink"))) (ELam ((PVar "symbolic")) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "B.fromArray")) (EListLit (EVar "source") (EVar "destination") (EVar "linked") (EVar "symbolic"))))))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload"))))) (EVar "outcome")))))
(DTest false "copyFile preserves binary payload through multiple blocks and aliases" (EApp (EVar "withScratchDir") (EVar "copyBinaryAndAliases")))
(DTest false "copyFile leaves its destination alone when the source is missing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "destination") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "destination")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "destination")) (ELit (LString "preserved"))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "fail") (EVar "err"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "copyFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (EVar "destination")) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "copying a missing file succeeded")))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "preserved")))) (EApp (EVar "readFile") (EVar "destination"))))))))))))
(DTest false "copyFile reports write and close failures" (EIf (EApp (EVar "fileExists") (ELit (LString "/dev/full"))) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "source")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "source")) (ELit (LString "hello"))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "fail") (EVar "err"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectErrContains") (ELit (LString "No space left"))) (EApp (EApp (EVar "copyFile") (EVar "source")) (ELit (LString "/dev/full")))))))))) (EVar "pass")))
(DTest false "errCode reads the token that opens a message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "errCode") (ELit (LString "ENOENT: No such file or directory")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EAI_NONAME"))) (EApp (EVar "errCode") (ELit (LString "EAI_NONAME: Name or service not known")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOTCAPABLE"))) (EApp (EVar "errCode") (ELit (LString "ENOTCAPABLE: a is outside the granted authority [\"b\"]")))))))
(DTest false "errCode is empty when no token opens the message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "boom")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "ENOENT")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString ": x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "enoent: x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "E: x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "Not a directory")))))))
(DProp false "errCode of a string with no colon-space is empty" ((pp "s" (TyCon "String"))) (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString ": "))) (EVar "s")) (EBinOp "==" (EApp (EVar "errCode") (EVar "s")) (ELit (LString "")))))
(DTest false "an error read about a path keeps its token first and names the path once" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT: p: x"))) (EApp (EApp (EVar "namePath") (ELit (LString "p"))) (ELit (LString "ENOENT: x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "p: boom"))) (EApp (EApp (EVar "namePath") (ELit (LString "p"))) (ELit (LString "boom")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT: p: x"))) (EApp (EApp (EVar "namePath") (ELit (LString "p"))) (ELit (LString "ENOENT: p: x")))))))
(DTest false "fixtureFilesIn lists only the top-level files, sorted" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")))))) (EApp (EVar "fixtureFilesIn") (EVar "dir"))))))
(DTest false "fixtureFilesIn of a directory holding only subdirectories is the floor Err" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "empty")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture files found"))))) (EApp (EVar "fixtureFilesIn") (EVar "root"))))))))
(DTest false "fixtureFilesIn names the entry it cannot examine" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "deep") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "deep")) (ELit (LString "broken"))))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "fixtureFilesIn") (EVar "deep"))))))))
(DTest false "examining a missing path names it" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "absent") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoLet false false (PVar "named") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "absent"))) (ELit (LString ": No such file or directory")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (EVar "named")) (EApp (EVar "Err") (EVar "named")) (EApp (EVar "Err") (EVar "named")))) (EListLit (EApp (EVar "text") (EApp (EVar "isDir") (EVar "absent"))) (EApp (EVar "text") (EApp (EVar "isFile") (EVar "absent"))) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "False"))) (EApp (EVar "text") (EApp (EVar "stat") (EVar "absent")))))))))))
(DTest false "a failed primitive names the path it failed on" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "absent") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoLet false false (PVar "below") (EApp (EApp (EVar "join") (EVar "absent")) (ELit (LString "x")))) (DoLet false false (PVar "named") (ELam ((PVar "e")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "absent"))) (ELit (LString ": No such file or directory")))))) (DoLet false false (PVar "belowNamed") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString ": No such file or directory"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "named") (ELit (LString "ENOENT"))) (EApp (EVar "named") (ELit (LString "ENOENT"))) (EApp (EVar "named") (ELit (LString "ENOENT"))) (EApp (EVar "named") (ELit (LString "ENOENT"))))) (EListLit (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFile") (EVar "absent"))) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFileBytes") (EVar "absent"))) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "statFile") (EVar "absent"))) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "listDir") (EVar "absent"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "belowNamed") (EVar "belowNamed") (EVar "belowNamed"))) (EListLit (EApp (EApp (EVar "writeFile") (EVar "below")) (ELit (LString "a"))) (EApp (EApp (EVar "writeFileBytes") (EVar "below")) (EArrayLit (ELit (LInt 1)))) (EApp (EVar "makeDir") (EVar "below")))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "named") (ELit (LString "ENOENT"))) (EApp (EVar "named") (ELit (LString "ENOENT"))))) (EListLit (EApp (EVar "removeFile") (EVar "absent")) (EApp (EApp (EVar "rename") (EVar "absent")) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "other")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EISDIR: ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ": Is a directory"))))) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFile") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EISDIR: ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ": Is a directory"))))) (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFileBytes") (EVar "dir")))))))))))
(DTest false "an error that already names the path is not named twice" (EBlock (DoLet false false (PVar "refused") (ELit (LString "ENOTCAPABLE: cfg/../x is outside the granted authority [\"cfg/*\"]"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "refused") (ELit (LString "ENOENT: cfg/y: No such file or directory")))) (EListLit (EApp (EApp (EVar "namePath") (ELit (LString "cfg/../x"))) (EVar "refused")) (EApp (EApp (EVar "namePath") (ELit (LString "cfg/y"))) (ELit (LString "ENOENT: No such file or directory"))))))))
(DTest false "fixtureFilesIn of a missing directory is the host's listDir Err" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent"))))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "fixtureFilesIn") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent"))))))))
(DTypeSig false "withSourceTree" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation")))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withSourceTree" ((PVar "check")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "src")))) (DoExpr (EMatch (EApp (EVar "buildGlobTree") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the tree: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFileBytes") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "sub/bin.dat")))) (EArrayLit (ELit (LInt 0)) (ELit (LInt 255)) (ELit (LInt 10)) (ELit (LInt 128)) (ELit (LInt 97)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not write the binary file: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "check") (EVar "src")) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dst")))))))))))))
(DTypeSig false "relativeTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relativeTo" ((PVar "root") (PVar "p")) (EApp (EApp (EVar "drop") (EBinOp "+" (EApp (EVar "stringLength") (EVar "root")) (ELit (LInt 1)))) (EVar "p")))
(DTypeSig false "contents" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DFunDef false "contents" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "text") (EApp (EVar "walkFiles") (EVar "root")))) (ELam ((PVar "files")) (EApp (EApp (EVar "readEach") (EVar "root")) (EVar "files")))))
(DTypeSig false "readEach" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int")))))))))
(DFunDef false "readEach" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "readEach" ((PVar "root") (PCons (PVar "p") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "p"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readEach") (EVar "root")) (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (ETuple (EApp (EApp (EVar "relativeTo") (EVar "root")) (EVar "p")) (EVar "bytes")) (EVar "more"))))))))
(DTypeSig false "entries" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "entries" ((PVar "root")) (EApp (EApp (EVar "map") (ELam ((PVar "paths")) (EApp (EVar "sort") (EApp (EApp (EVar "map") (EApp (EVar "relativeTo") (EVar "root"))) (EVar "paths"))))) (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "walkDir") (EVar "root")))))
(DTypeSig false "treeEntries" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "treeEntries" () (EListLit (ELit (LString "a.txt")) (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "m.mdk")) (ELit (LString "sub")) (ELit (LString "sub/b.txt")) (ELit (LString "sub/bin.dat")) (ELit (LString "sub/deep")) (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")) (ELit (LString "zed")) (ELit (LString "zed/e.txt"))))
(DTest false "copyTree copies a nested tree, an empty directory included, byte for byte" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "contents") (EVar "src"))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "contents") (EVar "dst"))) (ELam ((PVar "after")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "entries") (EVar "src"))) (ELam ((PVar "srcEntries")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "entries") (EVar "dst"))) (ELam ((PVar "dstEntries")) (EApp (EVar "Ok") (ETuple (EVar "before") (EVar "after") (EVar "srcEntries") (EVar "dstEntries")))))))))))))))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PTuple (PVar "before") (PVar "after") (PVar "srcEntries") (PVar "dstEntries"))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "before")) (EVar "after")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EVar "length") (EVar "after"))) (EApp (EApp (EVar "expectEqual") (EVar "treeEntries")) (EVar "srcEntries")) (EApp (EApp (EVar "expectEqual") (EVar "treeEntries")) (EVar "dstEntries")))))) (EVar "outcome")))))))
(DTest false "copyTree refuses an existing file as dst and writes nothing" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "dst")) (ELit (LString "keep"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "keep")))) (EApp (EVar "readFile") (EVar "dst"))))))))))
(DTest false "copyTree refuses an existing directory as dst and writes nothing" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EMatch (EApp (EVar "makeDirAll") (EVar "dst")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "text") (EApp (EVar "walkDir") (EVar "dst")))))))))))
(DTest false "copyTree refuses an empty dst and writes nothing" (EApp (EVar "withSourceTree") (ELam ((PVar "src") PWild) (EBlock (DoLet false false (PVar "before") (EApp (EVar "listDir") (ELit (LString ".")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "ENOENT: copyTree: empty path")))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "listDir") (ELit (LString ".")))))))))))
(DTest false "copyTree refuses an empty src and creates no dst" (EApp (EVar "withSourceTree") (ELam (PWild (PVar "dst")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "ENOENT: copyTree: empty path")))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (ELit (LString ""))) (EVar "dst")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "dst"))))))))
(DTest false "copyTree refuses a dangling symbolic link as dst, however many slashes follow it, and does not create its target" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EApp (EVar "dirname") (EVar "dst"))) (ELit (LString "link-target")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (EVar "target") (EVar "dst"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "")))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "/: already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "/")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "//: already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "//")))))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "target")))))))))))))
(DTest false "copyTree accepts a dst with a trailing slash" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyTree") (EVar "src")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "/")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "entries") (EVar "dst"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "treeEntries"))) (EVar "outcome")))))))
(DTest false "copyTree of a missing src is an Err naming it and creates no dst" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "absent")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "missing")) (EVar "dst")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "dst"))))))))))
(DTest false "copyTree of a file src is not a directory and creates no dst" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "a.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": not a directory"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "file")) (EVar "dst")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "dst"))))))))))
(DTest false "copyTree creates the missing parents of dst" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "nested") (EApp (EApp (EVar "join") (EVar "dst")) (ELit (LString "p/q/copy")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "nested")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "entries") (EVar "nested"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "treeEntries"))) (EVar "outcome")))))))
(DTest false "copyTree into a directory inside src copies src as it was" (EApp (EVar "withSourceTree") (ELam ((PVar "src") PWild) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "copy")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "contents") (EVar "src"))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "inside")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "contents") (EVar "inside"))) (ELam ((PVar "after")) (EApp (EVar "Ok") (ETuple (EVar "before") (EVar "after")))))))))))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PTuple (PVar "before") (PVar "after"))) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EVar "after")))) (EVar "outcome")))))))
(DTypeSig false "nulPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nulPath" ((PVar "dir") (PVar "name")) (EApp (EApp (EVar "join") (EVar "dir")) (EBinOp "++" (EVar "name") (ELit (LString "\0x")))))
(DTypeSig false "nulSetup" (TyFun (TyCon "String") (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "nulSetup" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a")))) (ELit (LString "keep")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "makeDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "d")))))))))
(DTypeSig false "nulFixture" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "nulFixture" ((PVar "body")) (EApp (EApp (EVar "withBuilt") (EVar "nulSetup")) (EVar "body")))
(DTypeSig false "nulUntouched" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Expectation"))))
(DFunDef false "nulUntouched" ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "keep")))) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "d"))))) (EApp (EApp (EVar "map") (EVar "sort")) (EApp (EVar "listDir") (EVar "dir")))))))
(DTypeSig false "nulRefuses" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))))
(DFunDef false "nulRefuses" ((PVar "call") (PVar "dir") (PVar "name")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "call") (EApp (EApp (EVar "nulPath") (EVar "dir")) (EVar "name"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))
(DTest false "readFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "readFile")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "readFileBytes refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "readFileBytes")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "hashFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "hashFile")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "canonicalizePath refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "canonicalizePath")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "statFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "statFile")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "fileMode refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "fileMode")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "listDir refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "listDir")) (EVar "dir")) (ELit (LString "d"))))))
(DTest false "fsync refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "fsync")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "fileExists answers False for a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a"))))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "d"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "writeFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (ELit (LString "v"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (ELit (LString "v"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "appendFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "appendFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (ELit (LString "v"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "appendFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (ELit (LString "v"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "appendFileExceptStdout refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "appendFileExceptStdout") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (ELit (LString "v"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "writeFileBytes refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "writeFileBytes") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "writeFileBytes") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "writeFileMode refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EApp (EVar "writeFileMode") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (EVar "ownerOnlyMode")) (ELit (LString "v"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "makeDir refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "makeDir")) (EVar "dir")) (ELit (LString "m"))))))
(DTest false "removeFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "removeFile")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "removeDir refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "removeDir")) (EVar "dir")) (ELit (LString "d"))))))
(DTest false "rename refuses a path holding a NUL, as source or as destination" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "rename") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "c")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "rename") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a")))) (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "c")))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTypeSig false "openKind" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "openKind" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "openKind" ((PCon "Err" (PVar "e"))) (EApp (EVar "debug") (EFieldAccess (EVar "e") "kind")))
(DTest false "openReader refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "InvalidInput"))) (EApp (EVar "openKind") (EApp (EVar "F.openReader") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "InvalidInput"))) (EApp (EVar "openKind") (EApp (EVar "F.openReader") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "openWriter refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "InvalidInput"))) (EApp (EVar "openKind") (EApp (EVar "F.openWriter") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "InvalidInput"))) (EApp (EVar "openKind") (EApp (EVar "F.openWriter") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "copyFile refuses a path holding a NUL, as source or as destination" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "ioCode") (EApp (EApp (EVar "copyFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "c")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "ioCode") (EApp (EApp (EVar "copyFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a")))) (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "findProgram finds sh as an absolute path to a regular file" (EMatch (EApp (EVar "findProgram") (ELit (LString "sh"))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "sh is not on PATH")))) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "found"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "endsWith") (ELit (LString "/sh"))) (EVar "found"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isFile") (EVar "found"))))))))
(DTest false "findProgram answers None for a name no PATH directory holds" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "no-such-program-fs-test")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "")))))))
(DTest false "findProgram returns an absolute name as given when it names a program" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "/bin/sh")))) (EApp (EVar "findProgram") (ELit (LString "/bin/sh")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "/bin/no-such-program-fs-test")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "/bin")))))))
(DTypeSig false "upToRoot" (TyCon "String"))
(DFunDef false "upToRoot" () (EApp (EApp (EVar "repeat") (ELit (LInt 64))) (ELit (LString "../"))))
(DTest false "findProgram takes a relative name with a slash from the current directory" (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "currentDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "here")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EVar "join") (EVar "here")) (EBinOp "++" (EVar "upToRoot") (ELit (LString "bin/sh")))))) (EApp (EVar "findProgram") (EBinOp "++" (EVar "upToRoot") (ELit (LString "bin/sh"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (EBinOp "++" (EVar "upToRoot") (ELit (LString "bin/no-such-program-fs-test"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "./no-such-program-fs-test")))))))))
(DTest false "findProgram needs an execute permission bit" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "runnable") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "runnable")))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "plain")))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "writeFileMode") (EVar "runnable")) (ELit (LInt 493))) (ELit (LString "#!/bin/sh\n"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "plain")) (ELit (LInt 420))) (ELit (LString "x")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EVar "runnable")) (EVar "None"))) (ETuple (EApp (EVar "findProgram") (EVar "runnable")) (EApp (EVar "findProgram") (EVar "plain"))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "could not write the fixtures"))))))))))
(DTest false "entryKind of a character device is SpecialFile" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SpecialFile"))) (EApp (EVar "entryKind") (ELit (LString "/dev/null")))))
(DTest false "entryKind of a named pipe is SpecialFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SpecialFile"))) (EApp (EVar "text") (EApp (EVar "entryKind") (EVar "pipe"))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "mkfifo failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTypeSig false "pipedText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ((atom "Exec" "sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "pipedText" ((PVar "pipe") (PVar "text")) (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "printf '%s' \"$2\" > \"$1\" &")) (ELit (LString "sh")) (EVar "pipe") (EVar "text"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Ok") (EVar "text"))) (arm (PVar "other") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the writer did not start: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))
(DTest false "readFile and readFileBytes of a named pipe read what was written to it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoLet false false (PVar "long") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 3000)) true)))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "three words here")))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "three words here")))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "long"))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (EVar "long"))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99))))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "abc")))) (ELam (PWild) (EApp (EVar "readFileBytes") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "")))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe")))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "mkfifo failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "sameContent of a named pipe is an InvalidInput Err and does not block" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit)) (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "pipe")) (EVar "InvalidInput")) (ELit (LString "Not a regular file"))))) (EApp (EApp (EVar "F.sameContent") (EVar "path")) (EVar "pipe")))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "replaceDurably keeps the permission bits of the file it replaces" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "kept")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writeFileMode") (EVar "target")) (ELit (LInt 420))) (ELit (LString "v1"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "kept.tmp")))) (EVar "target")) (ELit (LString "v2")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "v2")))) (EApp (EVar "readFile") (EVar "target"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 420)))) (EApp (EVar "fileMode") (EVar "target"))))))))))))
(DTest false "replaceDurably does not carry the set-user-ID bit over" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "setuid")))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "writeFileMode") (EVar "target")) (ELit (LInt 420))) (ELit (LString "v1"))) (EApp (EApp (EVar "setFileMode") (EVar "target")) (ELit (LInt 2541)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "setuid.tmp")))) (EVar "target")) (ELit (LString "v2")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EVar "target")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "replaceDurablyBytes writes bytes that are not UTF-8 and keeps the mode" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "bytes")))) (DoLet false false (PVar "payload") (EArrayLit (ELit (LInt 0)) (ELit (LInt 10)) (ELit (LInt 195)) (ELit (LInt 40)) (ELit (LInt 254)) (ELit (LInt 255)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writeFileMode") (EVar "target")) (ELit (LInt 420))) (ELit (LString "v1"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurablyBytes") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "bytes.tmp")))) (EVar "target")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "payload")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "payload"))) (EApp (EVar "readFileBytes") (EVar "target"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 420)))) (EApp (EVar "fileMode") (EVar "target"))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "bytes.tmp"))))))))))))))
(DTest false "replaceDurablyBytes does not widen a leftover staged file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "narrow")))) (DoLet false false (PVar "staged") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "narrow.tmp")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (ELit (LInt 511))) (ELit (LString "left over"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurablyBytes") (EVar "staged")) (EVar "target")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "readFileBytes") (EVar "target"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "ownerOnlyMode"))) (EApp (EVar "fileMode") (EVar "target"))))))))))))
(DTest false "replaceDurably creates a new file at the owner-only mode" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "new")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "new.tmp")))) (EVar "target")) (ELit (LString "v1")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "v1")))) (EApp (EVar "readFile") (EVar "target"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "ownerOnlyMode"))) (EApp (EVar "fileMode") (EVar "target"))))))))))
(DTypeSig false "buildTreeKinds" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildTreeKinds" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/dir")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/file.txt")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/dir/inner.txt")))) (ELit (LString "i")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "file.txt")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/lnfile")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "dir")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/lndir")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "nowhere")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/dangling")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "..")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/dir/up")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))
(DTypeSig false "withTreeKinds" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withTreeKinds" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildTreeKinds")) (EVar "check")))
(DTest false "walkTree lists each entry with its kind, a link never followed" (EApp (EVar "withTreeKinds") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dir"))) (EVar "Directory")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dir/inner.txt"))) (EVar "RegularFile")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dir/up"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt"))) (EVar "RegularFile")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "lndir"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "lnfile"))) (EVar "SymbolicLink"))) (EListLit))) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "root"))))))))
(DTest false "walkTree lists the files in the order walkFilesLenient does" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PTuple (PVar "entries") (PVar "problems")) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "kind"))) (EBinOp "==" (EVar "kind") (EVar "RegularFile")))) (EVar "entries")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "fst") (EApp (EVar "walkFilesLenient") (EVar "dir")))) (EVar "files")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "problems")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "m.mdk")) (ELit (LString "sub")) (ELit (LString "sub/b.txt")) (ELit (LString "sub/deep")) (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")) (ELit (LString "zed")) (ELit (LString "zed/e.txt"))))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "entries"))))))))))
(DTest false "walkTree asks a predicate that reads once for each entry it reaches" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "asked") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PTuple (PVar "entries") (PVar "problems")) (EApp (EApp (EVar "walkTree") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "holdsX") (EVar "asked")) (EVar "path"))))) (EVar "dir"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "m.mdk")) (ELit (LString "zed")) (ELit (LString "zed/e.txt")))) (EListLit) (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "m.mdk")) (ELit (LString "sub")) (ELit (LString "zed")) (ELit (LString "zed/e.txt")))))) (ETuple (EApp (EApp (EVar "map") (EVar "fst")) (EVar "entries")) (EVar "problems") (EApp (EVar "sort") (EUnOp "!" (EVar "asked"))))))))))
(DTest false "walkTree sorts a name that sorts before the slash ahead of the directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildTricky") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a b")) (ELit (LString "a-d")) (ELit (LString "a.c")) (ELit (LString "a")) (ELit (LString "a/x"))))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "fst") (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))))))))))
(DTest false "walkTree does not enter a directory keep refuses" (EApp (EVar "withTreeKinds") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoLet false false (PVar "dirPath") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dir")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt"))) (EVar "RegularFile")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "lndir"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "lnfile"))) (EVar "SymbolicLink"))) (EListLit))) (EApp (EApp (EVar "walkTree") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "dirPath")))) (EVar "root"))))))))
(DTest false "walkTree reports no problem for a dangling link, kept or refused" (EApp (EVar "withTreeKinds") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoLet false false (PVar "broken") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "snd") (EApp (EApp (EVar "walkTree") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "broken")))) (EVar "root")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "snd") (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "root")))))))))))
(DTest false "walkTree never tests the root" (EApp (EVar "withTreeKinds") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoLet false false (PVar "only") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "only"))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "fst") (EApp (EApp (EVar "walkTree") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "only")))) (EVar "root"))))))))))
(DTest false "walkTree of a missing root is no entries and one problem naming the root" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EMatch (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "root")) (arm (PTuple (PList) (PList (PVar "problem"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "root"))) (EFieldAccess (EVar "problem") "subject")) (EApp (EApp (EVar "expectEqual") (EVar "NotFound")) (EFieldAccess (EVar "problem") "kind")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EFieldAccess (EVar "problem") "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "No such file or directory"))) (EFieldAccess (EVar "problem") "message"))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "unexpected: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "walkTree keeps a path that holds a colon and a space intact" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "x: y")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EVar "sub")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "sub")) (ELit (LString "a: b.txt")))) (ELit (LString "t"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EVar "sub") (EVar "Directory")) (ETuple (EApp (EApp (EVar "join") (EVar "sub")) (ELit (LString "a: b.txt"))) (EVar "RegularFile"))) (EListLit))) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))))))))))))
(DTest false "walkTree lists a directory it cannot read and reports it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "closed")))) (DoExpr (EMatch (ETuple (EApp (EVar "makeDirAll") (EVar "sub")) (EApp (EApp (EVar "runVerb") (ELit (LString "chmod"))) (EListLit (ELit (LString "000")) (EVar "sub"))) (EApp (EApp (EVar "runVerb") (ELit (LString "id"))) (EListLit (ELit (LString "-u"))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "uid") PWild))) () (EBlock (DoLet false false (PVar "result") (EIf (EBinOp "==" (EVar "uid") (ELit (LString "0\n"))) (EVar "pass") (EMatch (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir")) (arm (PTuple (PList (PTuple (PVar "path") (PCon "Directory"))) (PList (PVar "problem"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "sub")) (EVar "path")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "sub"))) (EFieldAccess (EVar "problem") "subject")) (EApp (EApp (EVar "expectEqual") (EVar "PermissionDenied")) (EFieldAccess (EVar "problem") "kind")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EACCES"))) (EFieldAccess (EVar "problem") "code"))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "unexpected: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "chmod"))) (EListLit (ELit (LString "755")) (EVar "sub"))) (arm (PCon "Ok" PWild) () (EVar "result")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "cleanup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "walkTree names an entry whose name is not UTF-8 as InvalidData and goes on" (EApp (EVar "withByteNamedFile") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "�")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "ok.txt"))) (EVar "RegularFile"))) (EListLit (ERecordCreate "IoError" ((fa "kind" (EVar "InvalidData")) (fa "code" (ELit (LString "EILSEQ"))) (fa "subject" (EApp (EVar "Some") (EVar "bad"))) (fa "message" (ELit (LString "the name of this entry is not UTF-8, so no path names it")))))))) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("file") "F"))
(DUse false (UseGroup ("fs") ((mem "FileKind" true) (mem "copyFile" false) (mem "copyTree" false) (mem "editFile" false) (mem "entryKind" false) (mem "errCode" false) (mem "findProgram" false) (mem "fixtureFilesIn" false) (mem "glob" false) (mem "isDir" false) (mem "isFile" false) (mem "makeDirAll" false) (mem "makeDirAllDurably" false) (mem "readLines" false) (mem "replaceDurably" false) (mem "replaceDurablyBytes" false) (mem "stat" false) (mem "walkDir" false) (mem "walkFiles" false) (mem "walkFilesLenient" false) (mem "walkFilesLenientSkipping" false) (mem "walkFilesSkipping" false) (mem "walkTree" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" true) (mem "Kind" true) (mem "fromHostTextAt" false) (mem "newAt" false) (mem "toHostText" false))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "drop" false) (mem "endsWith" false) (mem "repeat" false) (mem "startsWith" false))))
(DUse false (UseGroup ("path") ((mem "dirname" false) (mem "join" false) (mem "matchGlob" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectErrContains" false) (mem "expectFalse" false) (mem "expectOkThen" false) (mem "expectTrue" false) (mem "fail" false) (mem "pass" false))))
(DUse false (UseGroup ("io") ((mem "ownerOnlyMode" false) (mem "runVerb" false))))
(DUse false (UseGroup ("test_process") ((mem "makeSymlink" false) (mem "scratchDir" false) (mem "withScratchDir" false))))
(DTest false "readFile of a file that is not UTF-8 is an Err naming readFileBytes" (EMatch (EApp (EVar "scratchDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no scratch directory: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "not-utf8.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid UTF-8 (use readFileBytes for raw bytes)")))) (EApp (EVar "readFile") (EVar "path"))))))))))
(DTest false "a dangling link names an entry and a trailing slash requires a directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "link")))) (DoExpr (EMatch (EApp (EApp (EVar "makeSymlink") (ELit (LString "missing"))) (EVar "link")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EVar "pathEntryExists") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "link"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EBinOp "++" (EVar "link") (ELit (LString "/"))))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EBinOp "++" (EVar "link") (ELit (LString "/."))))) (EApp (EVar "expectTrue") (EApp (EVar "pathEntryExists") (EBinOp "++" (EVar "dir") (ELit (LString "/"))))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EBinOp "++" (EVar "link") (ELit (LString "\0"))))))))))))))
(DTest false "rename refuses a link and renameLink moves one" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "link")))) (DoLet false false (PVar "moved") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "moved")))) (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt")))) (DoLet false false (PVar "prepared") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "file")) (ELit (LString "text")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "makeSymlink") (ELit (LString "file.txt"))) (EVar "link"))))))) (DoExpr (EMatch (EVar "prepared") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTCAPABLE: ")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a symbolic link, which rename does not move; renameLink moves one")))) (EApp (EApp (EVar "rename") (EVar "link")) (EVar "moved"))) (EApp (EVar "expectTrue") (EApp (EVar "pathEntryExists") (EVar "link"))) (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "EINVAL: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))) (EApp (EApp (EVar "renameLink") (EVar "file")) (EVar "moved"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "renameLink") (EVar "link")) (EVar "moved"))) (EApp (EVar "expectFalse") (EApp (EVar "pathEntryExists") (EVar "link"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "file.txt")))) (EApp (EVar "readLink") (EVar "moved"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EVar "rename") (EVar "file")) (EVar "moved"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "False"))) (EApp (EVar "isSymlink") (EVar "moved"))))))))))))
(DTest false "readLines drops one final newline and the carriage return of each line" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false true (PVar "linesOf") (ELam ((PVar "text")) (ELet false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "lines.txt"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "readLines") (EVar "path")))))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "linesOf") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString ""))))) (EApp (EVar "linesOf") (ELit (LString "\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a"))))) (EApp (EVar "linesOf") (ELit (LString "a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (EApp (EVar "linesOf") (ELit (LString "a\nb\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "b"))))) (EApp (EVar "linesOf") (ELit (LString "a\r\nb\r\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "")) (ELit (LString "b")) (ELit (LString ""))))) (EApp (EVar "linesOf") (ELit (LString "a\n\nb\n\n")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString ""))))) (EApp (EVar "linesOf") (ELit (LString "a\n\r")))))))))))
(DTypeSig false "codeOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyCon "String")))
(DFunDef false "codeOf" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "codeOf" ((PCon "Err" (PVar "e"))) (EApp (EVar "errCode") (EVar "e")))
(DTypeSig false "ioCode" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "ioCode" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "ioCode" ((PCon "Err" (PVar "e"))) (EFieldAccess (EVar "e") "code"))
(DTypeSig false "text" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))
(DFunDef false "text" ((PVar "result")) (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EVar "result")))
(DTypeSig false "lenientText" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "IoError"))) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lenientText" ((PTuple (PVar "files") (PVar "errors"))) (ETuple (EVar "files") (EApp (EApp (EMethodRef "map") (EVar "toHostText")) (EVar "errors"))))
(DTypeSig false "namePath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namePath" ((PVar "path") (PVar "e")) (EApp (EVar "toHostText") (EApp (EApp (EVar "fromHostTextAt") (EVar "path")) (EVar "e"))))
(DTypeSig false "readUnderCfg" (TyFun (TyCon "String") (TyEffect ((atom "FileRead" "cfg/*")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readUnderCfg" ((PVar "name")) (EApp (EVar "readFile") (EBinOp "++" (ELit (LString "cfg/")) (EVar "name"))))
(DTypeSig false "buildErrorFixtures" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildErrorFixtures" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "f.txt")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "bad.bin")))) (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "full/inner")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))
(DTest false "file externs open an Err with the errno token of the failure" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildErrorFixtures") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "codeOf") (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EISDIR"))) (EApp (EVar "codeOf") (EApp (EVar "readFile") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EILSEQ"))) (EApp (EVar "codeOf") (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "bad.bin")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "codeOf") (EApp (EVar "makeDir") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOTEMPTY"))) (EApp (EVar "codeOf") (EApp (EVar "removeDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "full")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOTDIR"))) (EApp (EVar "codeOf") (EApp (EVar "listDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "f.txt")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOTCAPABLE"))) (EApp (EVar "codeOf") (EApp (EVar "readUnderCfg") (ELit (LString "../f.txt"))))))))))))
(DTest false "makeDirAll of a directory that exists is Ok" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAll") (EVar "dir"))))))
(DTypeSig false "buildMkdirFixtures" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildMkdirFixtures" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "adir")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "nowhere")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt"))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tofile")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "adir"))) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "todir")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))
(DTypeSig false "withBuilt" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation")))))
(DFunDef false "withBuilt" ((PVar "build") (PVar "check")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "build") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the fixtures: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "check") (EVar "dir")))))))
(DTypeSig false "withMkdirFixtures" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withMkdirFixtures" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildMkdirFixtures")) (EVar "check")))
(DTest false "makeDirAll of a regular file is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt")))))))))
(DTest false "makeDirAll of a dangling link is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))))))))
(DTest false "makeDirAll of a link to a file is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile")))))))))
(DTest false "makeDirAll of a link to a directory is Ok" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "todir"))))))))
(DTest false "makeDirAll of an existing directory named with a trailing slash is Ok" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "adir/"))))))))
(DTest false "makeDirAll of a new nested path is Ok and creates it" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "nested") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "n1/n2/n3")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Ok") (EVar "True")))) (ETuple (EApp (EVar "makeDirAll") (EVar "nested")) (EApp (EVar "isDir") (EVar "nested")))))))))
(DTest false "makeDirAll of a path below a regular file is an ENOTDIR Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt/sub"))))) (ELit (LString ": Not a directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt/sub")))))))))
(DTest false "makeDirAll of a path below a dangling link is an ENOENT Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x/y")))))))))))
(DTest false "makeDirAllDurably of a dangling link is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling")))))))))
(DTest false "makeDirAllDurably of a regular file is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt")))))))))
(DTest false "makeDirAllDurably of a link to a file is an EEXIST Err" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile")))))))))
(DTest false "makeDirAllDurably of /dev/null is an EEXIST Err" (EApp (EApp (EVar "expectEqual") (ELit (LString "EEXIST"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (ELit (LString "/dev/null"))))))
(DTest false "makeDirAllDurably below a dangling link is the ENOENT Err of makeDirAll" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x"))))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x")))))))))))
(DTest false "makeDirAllDurably two levels below a dangling link is the ENOENT Err of makeDirAll" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "ioCode") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x/y")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x/y"))))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dangling/x/y")))))))))))
(DTest false "makeDirAllDurably of an existing directory is Ok" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "adir"))))))))
(DTest false "makeDirAllDurably of a link to a directory is Ok" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "todir"))))))))
(DTest false "makeDirAllDurably of a new nested path is Ok and creates it" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "nested") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "n1/n2/n3")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Ok") (EVar "True")))) (ETuple (EApp (EVar "makeDirAllDurably") (EVar "nested")) (EApp (EVar "isDir") (EVar "nested")))))))))
(DTest false "makeDirAllDurably below a regular file is the ENOTDIR Err of makeDirAll" (EApp (EVar "withMkdirFixtures") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt/sub"))))) (ELit (LString ": Not a directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "file.txt/sub")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile/x/y"))))) (ELit (LString ": Not a directory"))))) (EApp (EVar "text") (EApp (EVar "makeDirAllDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tofile/x/y")))))))))))
(DTypeSig false "buildTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/deep")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/c.txt")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/deep/d.txt")))) (ELit (LString "d")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed/e.txt")))) (ELit (LString "e")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed/f.txt")))) (ELit (LString "f")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "g.txt")))) (ELit (LString "g")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))))))))))))))))))
(DTypeSig false "expectedWalk" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "expectedWalk" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listDir") (EVar "dir"))) (ELam ((PVar "names")) (EApp (EApp (EVar "expectedEntries") (EVar "dir")) (EVar "names")))))
(DTypeSig false "expectedEntries" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "expectedEntries" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "expectedEntries" ((PVar "dir") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "isDir") (EVar "full"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "False")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "full") (EVar "$sec$s")))) (EApp (EApp (EVar "expectedEntries") (EVar "dir")) (EVar "rest")))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "expectedWalk") (EVar "full"))) (ELam ((PVar "sub")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "expectedEntries") (EVar "dir")) (EVar "rest"))) (ELam ((PVar "tail")) (EApp (EVar "Ok") (EBinOp "::" (EVar "full") (EBinOp "++" (EMethodRef "sub") (EVar "tail")))))))))))))
(DTypeSig false "walkOrderCheck" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "walkOrderCheck" ((PVar "dir")) (EMatch (EApp (EVar "buildTree") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the tree: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (ETuple (EApp (EVar "walkDir") (EVar "dir")) (EApp (EVar "expectedWalk") (EVar "dir"))) (arm (PTuple (PCon "Ok" (PVar "got")) (PCon "Ok" (PVar "want"))) () (EApp (EApp (EVar "expectEqual") (EVar "want")) (EVar "got"))) (arm (PTuple (PCon "Err" (PVar "e")) PWild) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "walkDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PTuple PWild (PCon "Err" (PVar "e"))) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "the reference walk failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))))
(DTest false "walkDir lists a nested tree in document order, each directory before its contents" (EApp (EVar "withScratchDir") (EVar "walkOrderCheck")))
(DTypeSig false "writeEmptyFiles" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeEmptyFiles" ((PVar "dir") (PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "f")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (ELit (LString ""))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "writeEmptyFiles") (EVar "dir")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildWide" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "buildWide" ((PVar "root") (PVar "dirs0") (PVar "files")) (ELetGroup ((lgb "go" (clause ((PVar "dirs")) (EIf (EBinOp "==" (EVar "dirs") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EVar "join") (EVar "root")) (EBinOp "++" (EBinOp "++" (ELit (LString "d")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "dirs")))) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeEmptyFiles") (EVar "dir")) (EVar "files")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EVar "go") (EBinOp "-" (EVar "dirs") (ELit (LInt 1)))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "dirs0"))))
(DTypeSig false "wideCheck" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))))
(DFunDef false "wideCheck" ((PVar "count") (PVar "walk") (PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "buildWide") (EVar "dir")) (ELit (LInt 30))) (ELit (LInt 1000))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the tree: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EDictApp "count"))) (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EApp (EVar "walk") (EVar "dir")))))))
(DTest false "walkDir returns every entry of a tree of 30030 entries" (EApp (EVar "withScratchDir") (EApp (EApp (EVar "wideCheck") (ELit (LInt 30030))) (EVar "walkDir"))))
(DTypeSig false "fileState" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Float"))))))
(DFunDef false "fileState" ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "stat") (EVar "path")))) (ELam ((PVar "st")) (EApp (EVar "Ok") (ETuple (EVar "text") (EFieldAccess (EVar "st") "mtime"))))))))
(DTypeSig false "editOutcome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyTuple (TyCon "String") (TyCon "Float")) (TyTuple (TyCon "String") (TyCon "Float")) (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "Unit")))))))))
(DFunDef false "editOutcome" ((PVar "dir") (PVar "before") (PVar "edit")) (ELet false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target.txt"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "before"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileState") (EVar "path"))) (ELam ((PVar "s0")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "sleep"))) (EListLit (ELit (LString "1.1"))))) (ELam (PWild) (ELet false (PVar "r") (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "edit")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileState") (EVar "path"))) (ELam ((PVar "s1")) (EApp (EVar "Ok") (ETuple (EVar "s0") (EVar "s1") (EVar "r"))))))))))))))))
(DTest false "editFile on an Err from the function writes nothing and is InvalidData about the path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "editOutcome") (EVar "dir")) (ELit (LString "abc"))) (ELam (PWild) (EApp (EVar "Err") (ELit (LString "nope"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "s0") (PVar "s1") (PVar "r"))) () (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EVar "s0") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": nope")))))) (ETuple (EVar "s1") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EVar "r")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ETuple (EVar "InvalidData") (EApp (EVar "Some") (EVar "path")) (ELit (LString "nope"))))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "kind") (EFieldAccess (EVar "e") "subject") (EFieldAccess (EVar "e") "message")))) (EVar "r"))))))))))))
(DTest false "editFile names the path in front of the function's own text, whatever it begins with" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "editOutcome") (EVar "dir")) (ELit (LString "abc"))) (ELam (PWild) (EApp (EVar "Err") (ELit (LString "ERROR: parse failed"))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "s0") (PVar "s1") (PVar "r"))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "s0") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target.txt"))))) (ELit (LString ": ERROR: parse failed")))))) (ETuple (EVar "s1") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EVar "r")))))))))
(DTest false "editFile with an Ok that changes nothing leaves text and mtime alone" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "editOutcome") (EVar "dir")) (ELit (LString "abc"))) (EVar "Ok")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "s0") (PVar "s1") (PVar "r"))) () (EApp (EApp (EVar "expectEqual") (ETuple (EVar "s0") (EApp (EVar "Ok") (ELit LUnit)))) (ETuple (EVar "s1") (EVar "r"))))))))
(DTest false "editFile writes when the text changes" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "editOutcome") (EVar "dir")) (ELit (LString "abc"))) (ELam ((PVar "s")) (EApp (EVar "Ok") (EBinOp "++" (EVar "s") (ELit (LString "d")))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PTuple (PVar "t0") (PVar "m0")) (PTuple (PVar "t1") (PVar "m1")) (PVar "r"))) () (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "abc")) (ELit (LString "abcd")) (EVar "True") (EApp (EVar "Ok") (ELit LUnit)))) (ETuple (EVar "t0") (EVar "t1") (EBinOp ">" (EVar "m1") (EVar "m0")) (EVar "r"))))))))
(DTest false "editFile runs a function that reads another file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "target.txt")))) (DoLet false false (PVar "other") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "other.txt")))) (DoLet false true (PVar "appendOther") (ELam ((PVar "text")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "text") (EVar "$sec$s")))) (EApp (EVar "readFile") (EVar "other"))))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "abc")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EVar "other")) (ELit (LString "def")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "toHostText")) (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "appendOther")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "readFile") (EVar "path"))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "abcdef")))) (EVar "outcome")))))))
(DTest false "editFile of a file that is not UTF-8 names the path once" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "not-utf8.bin")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit (ELit (LInt 97)) (ELit (LInt 192)) (ELit (LInt 174)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFile") (EVar "path")))) (EApp (EVar "text") (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "Ok")))))))))))
(DTest false "editFile on a write failure names the path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "readonly.txt")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "abc"))) (EApp (EApp (EVar "runVerb") (ELit (LString "chmod"))) (EListLit (ELit (LString "444")) (EVar "path"))) (EApp (EApp (EVar "runVerb") (ELit (LString "id"))) (EListLit (ELit (LString "-u"))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "uid") PWild))) () (EIf (EBinOp "==" (EVar "uid") (ELit (LString "0\n"))) (EVar "pass") (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": ")))) (EApp (EVar "text") (EApp (EApp (EVar "editFile") (EVar "path")) (ELam (PWild) (EApp (EVar "Ok") (ELit (LString "x"))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "editFile on a missing file is an Err naming the path" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectErrContains") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent.txt")))) (EApp (EVar "text") (EApp (EApp (EVar "editFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent.txt")))) (EVar "Ok")))))))
(DTypeSig false "buildGlobTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildGlobTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/deep")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "empty/inner")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "zed/e.txt")))) (ELit (LString "e")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/deep/d.mdk")))) (ELit (LString "d")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/x.mdk")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/b.txt")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "m.mdk")))) (ELit (LString "m")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.txt")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))))))))))))))))))
(DTypeSig false "withGlobTree" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withGlobTree" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildGlobTree")) (EVar "check")))
(DTypeSig false "rooted" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rooted" ((PVar "dir") (PVar "names")) (EApp (EApp (EMethodRef "map") (EApp (EVar "join") (EVar "dir"))) (EVar "names")))
(DTest false "walkFiles lists only files, in sorted order" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")) (ELit (LString "sub/b.txt")) (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")) (ELit (LString "zed/e.txt")))))) (EApp (EVar "walkFiles") (EVar "dir"))))))
(DTest false "walkFiles of a directory with no files is Ok []" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "walkFiles") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "empty"))))))))
(DTest false "walkFiles of a missing root is an Err naming the root and the host's message" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": ")))) (EApp (EVar "walkFiles") (EVar "root"))))))))
(DTypeSig false "withByteNamedFile" (TyFun (TyFun (TyCon "String") (TyEffect ((atom "Exec" "sh") "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ((atom "Exec" "sh") "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withByteNamedFile" ((PVar "check")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "script") (ELit (LString "printf x > \"$1/$(printf '\\377')\"; printf y > \"$1/ok.txt\""))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "check") (EVar "dir"))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "rm -f \"$1\"/*")) (ELit (LString "sh")) (EVar "dir"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "result")) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "cleanup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString ""))))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "a walk names an entry whose name is not UTF-8 as such, and the lenient walk goes on past it" (EApp (EVar "withByteNamedFile") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "said") (EBinOp "++" (EBinOp "++" (ELit (LString "EILSEQ: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "�"))))) (ELit (LString ": the name of this entry is not UTF-8, so no path names it")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "said"))) (EApp (EVar "text") (EApp (EVar "walkFiles") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "ok.txt")))) (EListLit (EVar "said")))) (EApp (EVar "lenientText") (EApp (EVar "walkFilesLenient") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "InvalidData"))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "kind"))) (EApp (EVar "walkFiles") (EVar "dir")))))))))))
(DTest false "walkFilesSkipping of a missing root is an Err naming the root" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": ")))) (EApp (EApp (EVar "walkFilesSkipping") (ELam (PWild) (EVar "False"))) (EVar "root"))))))))
(DTest false "walkFilesSkipping does not enter a directory the predicate accepts" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")) (ELit (LString "zed/e.txt")))))) (EApp (EApp (EVar "walkFilesSkipping") (EApp (EVar "contains") (ELit (LString "/sub")))) (EVar "dir"))))))
(DTypeSig false "holdsX" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Bool")))))
(DFunDef false "holdsX" ((PVar "asked") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "::" (EVar "path") (EUnOp "!" (EVar "asked"))))) (DoExpr (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "isFile") (EApp (EApp (EVar "join") (EVar "path")) (ELit (LString "x.mdk"))))))))
(DTest false "walkFilesSkipping asks a predicate that reads once for each directory it reaches" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "asked") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "walkFilesSkipping") (EApp (EVar "holdsX") (EVar "asked"))) (EVar "dir"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")) (ELit (LString "zed/e.txt"))))) (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "sub")) (ELit (LString "zed")))))) (ETuple (EVar "walked") (EApp (EVar "sort") (EUnOp "!" (EVar "asked"))))))))))
(DTest false "walkFilesLenientSkipping asks a predicate that reads once for each directory it reaches" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "asked") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "walkFilesLenientSkipping") (EApp (EVar "holdsX") (EVar "asked"))) (EVar "dir"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")) (ELit (LString "zed/e.txt")))) (EListLit)) (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "sub")) (ELit (LString "zed")))))) (ETuple (EVar "walked") (EApp (EVar "sort") (EUnOp "!" (EVar "asked"))))))))))
(DTest false "walkFilesSkipping never tests the root itself" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/b.txt")) (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")))))) (EApp (EApp (EVar "walkFilesSkipping") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EMethodRef "sub")))) (EMethodRef "sub"))))))))
(DTest false "glob matches within one directory with *" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "m.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "*.mdk"))))))))
(DTest false "glob with ** crosses directories, zero included" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/**/*.mdk"))))))))
(DTest false "glob of a path without a wildcard names that file" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "m.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "m.mdk"))))))))
(DTest false "glob of a missing path without a wildcard is Ok []" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "nope.mdk"))))))))
(DTest false "glob of a directory path without a wildcard is Ok []" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub"))))))))
(DTest false "glob under a missing prefix directory is an Err naming it" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ": ")))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "prefix")) (ELit (LString "*.mdk"))))))))))
(DTypeSig false "buildDangling" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildDangling" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dang/deep")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dang/top.txt")))) (ELit (LString "t")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "nowhere")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dang/deep/broken")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))
(DTypeSig false "withDangling" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withDangling" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildDangling")) (EVar "check")))
(DTest false "glob does not examine entries below the depth its pattern reaches" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/top.txt")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/*.txt"))))))))
(DTest false "glob with a ** segment walks the whole tree and meets the dangling link" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectErrContains") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep/broken: ")))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/**/*.txt"))))))))
(DTest false "walkDir names the entry it cannot examine" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectErrContains") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep/broken: ")))) (EApp (EVar "walkDir") (EVar "dir"))))))
(DTest false "walkDir of a missing root is an Err naming the root" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": ")))) (EApp (EVar "walkDir") (EVar "root"))))))))
(DTest false "walkFiles names the entry that failed" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectErrContains") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep/broken: ")))) (EApp (EVar "walkFiles") (EVar "dir"))))))
(DTest false "glob of two segments reaches exactly two levels" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/b.txt")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/*.txt"))))))))
(DTypeSig false "topFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "topFiles" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "topFiles" ((PCons (PVar "n") (PVar "rest"))) (EMatch (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "isFile") (EVar "n"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "True")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "n") (EVar "$sec$s")))) (EApp (EVar "topFiles") (EVar "rest")))) (arm (PCon "Ok" (PCon "False")) () (EApp (EVar "topFiles") (EVar "rest")))))
(DTest false "glob with an empty prefix reads as the pattern does, without ./" (EMatch (EApp (EVar "listDir") (ELit (LString "."))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "listDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (EVar "sort")) (EApp (EVar "topFiles") (EVar "names")))) (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "glob") (ELit (LString "*"))))))))
(DTest false "walkFiles returns every file of a tree of 30030 entries" (EApp (EVar "withScratchDir") (EApp (EApp (EVar "wideCheck") (ELit (LInt 30000))) (EVar "walkFiles"))))
(DTest false "walkFiles orders by whole path when a name sorts before the slash" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildTricky") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a b")) (ELit (LString "a-d")) (ELit (LString "a.c")) (ELit (LString "a/x")))))) (EApp (EVar "walkFiles") (EVar "dir"))))))))
(DTypeSig false "buildTricky" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildTricky" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a/x")))) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a b")))) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a-d")))) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.c")))) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))
(DTypeSig false "buildDotTree" (TyFun (TyCon "String") (TyEffect ("FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildDotTree" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/objects")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/.hidden")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".venv/lib")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/inner")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/.dot")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "empty/nested")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".env")))) (ELit (LString "e")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "a.mdk")))) (ELit (LString "a")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/config")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/objects/x")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".git/.hidden/y")))) (ELit (LString "y")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString ".venv/lib/z.mdk")))) (ELit (LString "z")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/b.mdk")))) (ELit (LString "b")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/inner/c.mdk")))) (ELit (LString "c")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/inner/.hid")))) (ELit (LString "h")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "sub/.dot/d.mdk")))) (ELit (LString "d")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "withDotTree" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withDotTree" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildDotTree")) (EVar "check")))
(DTypeSig false "everyCandidate" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "everyCandidate" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "walkDir") (EVar "root")))) (ELam ((PVar "paths")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EVar "$sec$s")))) (EApp (EVar "slashDirs") (EVar "paths"))))))
(DTypeSig false "slashDirs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slashDirs" ((PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "slashDirs" ((PCons (PVar "p") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "isDir") (EVar "p")))) (ELam ((PVar "d")) (ELet false (PVar "marked") (EIf (EVar "d") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "/"))) (EVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "marked") (EVar "$sec$s")))) (EApp (EVar "slashDirs") (EVar "rest")))))))
(DTypeSig false "oracle" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "oracle" ((PVar "dir") (PVar "pattern")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "cs")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EApp (EVar "matchGlob") (EVar "pattern")) (EVar "c")) (EBinOp "==" (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "c")) (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "pattern")))))) (EVar "cs"))))) (EApp (EVar "everyCandidate") (EVar "dir"))))
(DTypeSig false "globAgrees" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyTuple (TyCon "String") (TyCon "Expectation"))))))
(DFunDef false "globAgrees" ((PVar "dir") (PVar "pattern")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "join") (EVar "dir")) (EVar "pattern"))) (DoExpr (ETuple (EVar "pattern") (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "oracle") (EVar "dir")) (EVar "full"))) (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "glob") (EVar "full"))))))))
(DTest false "glob equals the unpruned matchGlob filter on every pattern" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (EApp (EVar "globAgrees") (EVar "dir"))) (EListLit (ELit (LString "**/*")) (ELit (LString "**/*.mdk")) (ELit (LString "*")) (ELit (LString ".git/**")) (ELit (LString "sub/*/")) (ELit (LString "**/")) (ELit (LString ".*/")) (ELit (LString ".git/**/")) (ELit (LString "**/.*")) (ELit (LString "sub/**/*.mdk")) (ELit (LString "**/x")) (ELit (LString ".venv/**/*.mdk")) (ELit (LString "*/config")) (ELit (LString "sub/*")) (ELit (LString "empty/**/"))))))))
(DTest false "glob with ** skips dot directories but reaches dotfiles" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "**/*")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".env")) (ELit (LString "a.mdk")) (ELit (LString "sub/b.mdk")) (ELit (LString "sub/inner/.hid")) (ELit (LString "sub/inner/c.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/*")))))) (ETuple (ELit (LString "**/*.mdk")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.mdk")) (ELit (LString "sub/b.mdk")) (ELit (LString "sub/inner/c.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/*.mdk")))))) (ETuple (ELit (LString "**/.*")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".env")) (ELit (LString "sub/inner/.hid")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/.*")))))) (ETuple (ELit (LString "**/x")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/x")))))) (ETuple (ELit (LString "sub/**/*.mdk")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/b.mdk")) (ELit (LString "sub/inner/c.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/**/*.mdk")))))))))))
(DTest false "glob with * matches dot names, and a literal dot directory is entered" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "*")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".env")) (ELit (LString "a.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "*")))))) (ETuple (ELit (LString ".git/**")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".git/config")) (ELit (LString ".git/objects/x")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".git/**")))))) (ETuple (ELit (LString "*/config")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".git/config")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "*/config")))))) (ETuple (ELit (LString ".venv/**/*.mdk")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".venv/lib/z.mdk")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".venv/**/*.mdk")))))))))))
(DTest false "glob with a trailing slash finds directories, written with the slash" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "sub/*/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "sub/.dot/")) (ELit (LString "sub/inner/")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/*/")))))) (ETuple (ELit (LString "**/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "empty/")) (ELit (LString "empty/nested/")) (ELit (LString "sub/")) (ELit (LString "sub/inner/"))))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "**/")))))) (ETuple (ELit (LString ".*/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".git/")) (ELit (LString ".venv/")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".*/")))))) (ETuple (ELit (LString ".git/**/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString ".git/")) (ELit (LString ".git/objects/")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString ".git/**/")))))) (ETuple (ELit (LString "sub/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "sub/")))))) (ETuple (ELit (LString "a.mdk/")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.mdk/")))))))))))
(DTest false "glob of a trailing-slash pattern under a missing prefix is an Err" (EApp (EVar "withDotTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EApp (EApp (EVar "expectErrContains") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ": ")))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "prefix")) (ELit (LString "*/"))))))))))
(DTest false "glob does not enter a dot directory its pattern cannot reach" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectOkThen") (ELam ((PTuple (PVar "code") PWild PWild)) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "code")))) (EApp (EApp (EVar "runVerb") (ELit (LString "mv"))) (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep"))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/.deep")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/top.txt")))))) (EApp (EVar "glob") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/**/*.txt"))))))))))
(DTest false "writeFile to a full device is an Err" (EIf (EApp (EVar "fileExists") (ELit (LString "/dev/full"))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "No space left"))) (EApp (EApp (EVar "writeFile") (ELit (LString "/dev/full"))) (ELit (LString "hello")))) (EVar "pass")))
(DTest false "appendFile to a full device is an Err" (EIf (EApp (EVar "fileExists") (ELit (LString "/dev/full"))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "No space left"))) (EApp (EApp (EVar "appendFile") (ELit (LString "/dev/full"))) (ELit (LString "hello")))) (EVar "pass")))
(DTest false "writeFileBytes to a full device is an Err" (EIf (EApp (EVar "fileExists") (ELit (LString "/dev/full"))) (EApp (EApp (EVar "expectErrContains") (ELit (LString "No space left"))) (EApp (EApp (EVar "writeFileBytes") (ELit (LString "/dev/full"))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EVar "pass")))
(DTypeSig false "copyBinaryAndAliases" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "copyBinaryAndAliases" ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "source")))) (DoLet false false (PVar "dst") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "destination")))) (DoLet false false (PVar "link") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "hardlink")))) (DoLet false false (PVar "symlink") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "symlink")))) (DoLet false false (PVar "payload") (EApp (EApp (EVar "A.makeWith") (ELit (LInt 140000))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 256)))))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFileBytes") (EVar "src")) (EVar "payload"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "dst")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "src")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (EVar "src") (EVar "link")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") PWild (PVar "err")) () (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Err") (EVar "err")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "link")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (EVar "src") (EVar "symlink")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "symlinkCode") PWild (PVar "symlinkErr")) () (EIf (EBinOp "/=" (EVar "symlinkCode") (ELit (LInt 0))) (EApp (EVar "Err") (EVar "symlinkErr")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyFile") (EVar "src")) (EVar "symlink")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "src"))) (ELam ((PVar "source")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "dst"))) (ELam ((PVar "destination")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "link"))) (ELam ((PVar "linked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "symlink"))) (ELam ((PVar "symbolic")) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "B.fromArray")) (EListLit (EVar "source") (EVar "destination") (EVar "linked") (EVar "symbolic"))))))))))))))))))))))))))))))))))))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload")) (EApp (EVar "B.fromArray") (EVar "payload"))))) (EVar "outcome")))))
(DTest false "copyFile preserves binary payload through multiple blocks and aliases" (EApp (EVar "withScratchDir") (EVar "copyBinaryAndAliases")))
(DTest false "copyFile leaves its destination alone when the source is missing" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "destination") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "destination")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "destination")) (ELit (LString "preserved"))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "fail") (EVar "err"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "copyFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "missing")))) (EVar "destination")) (arm (PCon "Ok" PWild) () (EApp (EVar "fail") (ELit (LString "copying a missing file succeeded")))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "preserved")))) (EApp (EVar "readFile") (EVar "destination"))))))))))))
(DTest false "copyFile reports write and close failures" (EIf (EApp (EVar "fileExists") (ELit (LString "/dev/full"))) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "source")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EVar "source")) (ELit (LString "hello"))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "fail") (EVar "err"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectErrContains") (ELit (LString "No space left"))) (EApp (EApp (EVar "copyFile") (EVar "source")) (ELit (LString "/dev/full")))))))))) (EVar "pass")))
(DTest false "errCode reads the token that opens a message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EApp (EVar "errCode") (ELit (LString "ENOENT: No such file or directory")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EAI_NONAME"))) (EApp (EVar "errCode") (ELit (LString "EAI_NONAME: Name or service not known")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOTCAPABLE"))) (EApp (EVar "errCode") (ELit (LString "ENOTCAPABLE: a is outside the granted authority [\"b\"]")))))))
(DTest false "errCode is empty when no token opens the message" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "boom")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "ENOENT")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString ": x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "enoent: x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "E: x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "errCode") (ELit (LString "Not a directory")))))))
(DProp false "errCode of a string with no colon-space is empty" ((pp "s" (TyCon "String"))) (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString ": "))) (EVar "s")) (EBinOp "==" (EApp (EVar "errCode") (EVar "s")) (ELit (LString "")))))
(DTest false "an error read about a path keeps its token first and names the path once" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT: p: x"))) (EApp (EApp (EVar "namePath") (ELit (LString "p"))) (ELit (LString "ENOENT: x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "p: boom"))) (EApp (EApp (EVar "namePath") (ELit (LString "p"))) (ELit (LString "boom")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT: p: x"))) (EApp (EApp (EVar "namePath") (ELit (LString "p"))) (ELit (LString "ENOENT: p: x")))))))
(DTest false "fixtureFilesIn lists only the top-level files, sorted" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "m.mdk")))))) (EApp (EVar "fixtureFilesIn") (EVar "dir"))))))
(DTest false "fixtureFilesIn of a directory holding only subdirectories is the floor Err" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "empty")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": no fixture files found"))))) (EApp (EVar "fixtureFilesIn") (EVar "root"))))))))
(DTest false "fixtureFilesIn names the entry it cannot examine" (EApp (EVar "withDangling") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "deep") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dang/deep")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "deep")) (ELit (LString "broken"))))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "fixtureFilesIn") (EVar "deep"))))))))
(DTest false "examining a missing path names it" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "absent") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoLet false false (PVar "named") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "absent"))) (ELit (LString ": No such file or directory")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Err") (EVar "named")) (EApp (EVar "Err") (EVar "named")) (EApp (EVar "Err") (EVar "named")))) (EListLit (EApp (EVar "text") (EApp (EVar "isDir") (EVar "absent"))) (EApp (EVar "text") (EApp (EVar "isFile") (EVar "absent"))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "False"))) (EApp (EVar "text") (EApp (EVar "stat") (EVar "absent")))))))))))
(DTest false "a failed primitive names the path it failed on" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "absent") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoLet false false (PVar "below") (EApp (EApp (EVar "join") (EVar "absent")) (ELit (LString "x")))) (DoLet false false (PVar "named") (ELam ((PVar "e")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "absent"))) (ELit (LString ": No such file or directory")))))) (DoLet false false (PVar "belowNamed") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString ": No such file or directory"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "named") (ELit (LString "ENOENT"))) (EApp (EVar "named") (ELit (LString "ENOENT"))) (EApp (EVar "named") (ELit (LString "ENOENT"))) (EApp (EVar "named") (ELit (LString "ENOENT"))))) (EListLit (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFile") (EVar "absent"))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFileBytes") (EVar "absent"))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "statFile") (EVar "absent"))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "listDir") (EVar "absent"))))) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "belowNamed") (EVar "belowNamed") (EVar "belowNamed"))) (EListLit (EApp (EApp (EVar "writeFile") (EVar "below")) (ELit (LString "a"))) (EApp (EApp (EVar "writeFileBytes") (EVar "below")) (EArrayLit (ELit (LInt 1)))) (EApp (EVar "makeDir") (EVar "below")))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "named") (ELit (LString "ENOENT"))) (EApp (EVar "named") (ELit (LString "ENOENT"))))) (EListLit (EApp (EVar "removeFile") (EVar "absent")) (EApp (EApp (EVar "rename") (EVar "absent")) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "other")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EISDIR: ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ": Is a directory"))))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFile") (EVar "dir")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EISDIR: ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ": Is a directory"))))) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EVar "readFileBytes") (EVar "dir")))))))))))
(DTest false "an error that already names the path is not named twice" (EBlock (DoLet false false (PVar "refused") (ELit (LString "ENOTCAPABLE: cfg/../x is outside the granted authority [\"cfg/*\"]"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "refused") (ELit (LString "ENOENT: cfg/y: No such file or directory")))) (EListLit (EApp (EApp (EVar "namePath") (ELit (LString "cfg/../x"))) (EVar "refused")) (EApp (EApp (EVar "namePath") (ELit (LString "cfg/y"))) (ELit (LString "ENOENT: No such file or directory"))))))))
(DTest false "fixtureFilesIn of a missing directory is the host's listDir Err" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent"))))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "fixtureFilesIn") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent"))))))))
(DTypeSig false "withSourceTree" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation")))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withSourceTree" ((PVar "check")) (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "src")))) (DoExpr (EMatch (EApp (EVar "buildGlobTree") (EVar "src")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not build the tree: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFileBytes") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "sub/bin.dat")))) (EArrayLit (ELit (LInt 0)) (ELit (LInt 255)) (ELit (LInt 10)) (ELit (LInt 128)) (ELit (LInt 97)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not write the binary file: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "check") (EVar "src")) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "dst")))))))))))))
(DTypeSig false "relativeTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relativeTo" ((PVar "root") (PVar "p")) (EApp (EApp (EVar "drop") (EBinOp "+" (EApp (EVar "stringLength") (EVar "root")) (ELit (LInt 1)))) (EVar "p")))
(DTypeSig false "contents" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DFunDef false "contents" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "text") (EApp (EVar "walkFiles") (EVar "root")))) (ELam ((PVar "files")) (EApp (EApp (EVar "readEach") (EVar "root")) (EVar "files")))))
(DTypeSig false "readEach" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int")))))))))
(DFunDef false "readEach" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "readEach" ((PVar "root") (PCons (PVar "p") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFileBytes") (EVar "p"))) (ELam ((PVar "bytes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "readEach") (EVar "root")) (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (ETuple (EApp (EApp (EVar "relativeTo") (EVar "root")) (EVar "p")) (EVar "bytes")) (EVar "more"))))))))
(DTypeSig false "entries" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "entries" ((PVar "root")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "paths")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EApp (EVar "relativeTo") (EVar "root"))) (EVar "paths"))))) (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "walkDir") (EVar "root")))))
(DTypeSig false "treeEntries" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "treeEntries" () (EListLit (ELit (LString "a.txt")) (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "m.mdk")) (ELit (LString "sub")) (ELit (LString "sub/b.txt")) (ELit (LString "sub/bin.dat")) (ELit (LString "sub/deep")) (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")) (ELit (LString "zed")) (ELit (LString "zed/e.txt"))))
(DTest false "copyTree copies a nested tree, an empty directory included, byte for byte" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "contents") (EVar "src"))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "contents") (EVar "dst"))) (ELam ((PVar "after")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "entries") (EVar "src"))) (ELam ((PVar "srcEntries")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "entries") (EVar "dst"))) (ELam ((PVar "dstEntries")) (EApp (EVar "Ok") (ETuple (EVar "before") (EVar "after") (EVar "srcEntries") (EVar "dstEntries")))))))))))))))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PTuple (PVar "before") (PVar "after") (PVar "srcEntries") (PVar "dstEntries"))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "before")) (EVar "after")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EMethodRef "length") (EVar "after"))) (EApp (EApp (EVar "expectEqual") (EVar "treeEntries")) (EVar "srcEntries")) (EApp (EApp (EVar "expectEqual") (EVar "treeEntries")) (EVar "dstEntries")))))) (EVar "outcome")))))))
(DTest false "copyTree refuses an existing file as dst and writes nothing" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EMatch (EApp (EApp (EVar "writeFile") (EVar "dst")) (ELit (LString "keep"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "keep")))) (EApp (EVar "readFile") (EVar "dst"))))))))))
(DTest false "copyTree refuses an existing directory as dst and writes nothing" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EMatch (EApp (EVar "makeDirAll") (EVar "dst")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "text") (EApp (EVar "walkDir") (EVar "dst")))))))))))
(DTest false "copyTree refuses an empty dst and writes nothing" (EApp (EVar "withSourceTree") (ELam ((PVar "src") PWild) (EBlock (DoLet false false (PVar "before") (EApp (EVar "listDir") (ELit (LString ".")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "ENOENT: copyTree: empty path")))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "listDir") (ELit (LString ".")))))))))))
(DTest false "copyTree refuses an empty src and creates no dst" (EApp (EVar "withSourceTree") (ELam (PWild (PVar "dst")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "ENOENT: copyTree: empty path")))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (ELit (LString ""))) (EVar "dst")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "dst"))))))))
(DTest false "copyTree refuses a dangling symbolic link as dst, however many slashes follow it, and does not create its target" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EApp (EVar "dirname") (EVar "dst"))) (ELit (LString "link-target")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (EVar "target") (EVar "dst"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "")))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString ": already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "dst")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "/: already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "/")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "EEXIST: ")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "//: already exists"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "src")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "//")))))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "target")))))))))))))
(DTest false "copyTree accepts a dst with a trailing slash" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyTree") (EVar "src")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dst"))) (ELit (LString "/")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "entries") (EVar "dst"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "treeEntries"))) (EVar "outcome")))))))
(DTest false "copyTree of a missing src is an Err naming it and creates no dst" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "absent")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOENT: ")) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString ": No such file or directory"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "missing")) (EVar "dst")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "dst"))))))))))
(DTest false "copyTree of a file src is not a directory and creates no dst" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "a.txt")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTDIR: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": not a directory"))))) (EApp (EVar "text") (EApp (EApp (EVar "copyTree") (EVar "file")) (EVar "dst")))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EVar "dst"))))))))))
(DTest false "copyTree creates the missing parents of dst" (EApp (EVar "withSourceTree") (ELam ((PVar "src") (PVar "dst")) (EBlock (DoLet false false (PVar "nested") (EApp (EApp (EVar "join") (EVar "dst")) (ELit (LString "p/q/copy")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "nested")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "entries") (EVar "nested"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "treeEntries"))) (EVar "outcome")))))))
(DTest false "copyTree into a directory inside src copies src as it was" (EApp (EVar "withSourceTree") (ELam ((PVar "src") PWild) (EBlock (DoLet false false (PVar "inside") (EApp (EApp (EVar "join") (EVar "src")) (ELit (LString "copy")))) (DoLet false false (PVar "outcome") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "contents") (EVar "src"))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "copyTree") (EVar "src")) (EVar "inside")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "contents") (EVar "inside"))) (ELam ((PVar "after")) (EApp (EVar "Ok") (ETuple (EVar "before") (EVar "after")))))))))))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PTuple (PVar "before") (PVar "after"))) (EApp (EApp (EVar "expectEqual") (EVar "before")) (EVar "after")))) (EVar "outcome")))))))
(DTypeSig false "nulPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nulPath" ((PVar "dir") (PVar "name")) (EApp (EApp (EVar "join") (EVar "dir")) (EBinOp "++" (EVar "name") (ELit (LString "\0x")))))
(DTypeSig false "nulSetup" (TyFun (TyCon "String") (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "nulSetup" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a")))) (ELit (LString "keep")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "makeDir") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "d")))))))))
(DTypeSig false "nulFixture" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "nulFixture" ((PVar "body")) (EApp (EApp (EVar "withBuilt") (EVar "nulSetup")) (EVar "body")))
(DTypeSig false "nulUntouched" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Expectation"))))
(DFunDef false "nulUntouched" ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "keep")))) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "a")) (ELit (LString "d"))))) (EApp (EApp (EMethodRef "map") (EVar "sort")) (EApp (EVar "listDir") (EVar "dir")))))))
(DTypeSig false "nulRefuses" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))))
(DFunDef false "nulRefuses" ((PVar "call") (PVar "dir") (PVar "name")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EVar "call") (EApp (EApp (EVar "nulPath") (EVar "dir")) (EVar "name"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))
(DTest false "readFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "readFile")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "readFileBytes refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "readFileBytes")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "hashFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "hashFile")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "canonicalizePath refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "canonicalizePath")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "statFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "statFile")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "fileMode refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "fileMode")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "listDir refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "listDir")) (EVar "dir")) (ELit (LString "d"))))))
(DTest false "fsync refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "fsync")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "fileExists answers False for a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a"))))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "d"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "writeFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (ELit (LString "v"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (ELit (LString "v"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "appendFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "appendFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (ELit (LString "v"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "appendFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (ELit (LString "v"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "appendFileExceptStdout refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "appendFileExceptStdout") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (ELit (LString "v"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "writeFileBytes refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "writeFileBytes") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "writeFileBytes") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "writeFileMode refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EApp (EVar "writeFileMode") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))) (EVar "ownerOnlyMode")) (ELit (LString "v"))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "makeDir refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "makeDir")) (EVar "dir")) (ELit (LString "m"))))))
(DTest false "removeFile refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "removeFile")) (EVar "dir")) (ELit (LString "a"))))))
(DTest false "removeDir refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "nulRefuses") (EVar "removeDir")) (EVar "dir")) (ELit (LString "d"))))))
(DTest false "rename refuses a path holding a NUL, as source or as destination" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "rename") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "c")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "codeOf") (EApp (EApp (EVar "rename") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a")))) (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "c")))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTypeSig false "openKind" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")) (TyCon "String")))
(DFunDef false "openKind" ((PCon "Ok" PWild)) (ELit (LString "Ok")))
(DFunDef false "openKind" ((PCon "Err" (PVar "e"))) (EApp (EMethodRef "debug") (EFieldAccess (EVar "e") "kind")))
(DTest false "openReader refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "InvalidInput"))) (EApp (EVar "openKind") (EApp (EVar "F.openReader") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "InvalidInput"))) (EApp (EVar "openKind") (EApp (EVar "F.openReader") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "openWriter refuses a path holding a NUL" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "InvalidInput"))) (EApp (EVar "openKind") (EApp (EVar "F.openWriter") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "InvalidInput"))) (EApp (EVar "openKind") (EApp (EVar "F.openWriter") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "copyFile refuses a path holding a NUL, as source or as destination" (EApp (EVar "nulFixture") (ELam ((PVar "dir")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "ioCode") (EApp (EApp (EVar "copyFile") (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "a")))) (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "c")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "EINVAL"))) (EApp (EVar "ioCode") (EApp (EApp (EVar "copyFile") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a")))) (EApp (EApp (EVar "nulPath") (EVar "dir")) (ELit (LString "w")))))) (EApp (EVar "nulUntouched") (EVar "dir")))))))
(DTest false "findProgram finds sh as an absolute path to a regular file" (EMatch (EApp (EVar "findProgram") (ELit (LString "sh"))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "sh is not on PATH")))) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "found"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "endsWith") (ELit (LString "/sh"))) (EVar "found"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "isFile") (EVar "found"))))))))
(DTest false "findProgram answers None for a name no PATH directory holds" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "no-such-program-fs-test")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "")))))))
(DTest false "findProgram returns an absolute name as given when it names a program" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "/bin/sh")))) (EApp (EVar "findProgram") (ELit (LString "/bin/sh")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "/bin/no-such-program-fs-test")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "/bin")))))))
(DTypeSig false "upToRoot" (TyCon "String"))
(DFunDef false "upToRoot" () (EApp (EApp (EVar "repeat") (ELit (LInt 64))) (ELit (LString "../"))))
(DTest false "findProgram takes a relative name with a slash from the current directory" (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "currentDir failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "here")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EVar "join") (EVar "here")) (EBinOp "++" (EVar "upToRoot") (ELit (LString "bin/sh")))))) (EApp (EVar "findProgram") (EBinOp "++" (EVar "upToRoot") (ELit (LString "bin/sh"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (EBinOp "++" (EVar "upToRoot") (ELit (LString "bin/no-such-program-fs-test"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "findProgram") (ELit (LString "./no-such-program-fs-test")))))))))
(DTest false "findProgram needs an execute permission bit" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "runnable") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "runnable")))) (DoLet false false (PVar "plain") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "plain")))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "writeFileMode") (EVar "runnable")) (ELit (LInt 493))) (ELit (LString "#!/bin/sh\n"))) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "plain")) (ELit (LInt 420))) (ELit (LString "x")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EVar "runnable")) (EVar "None"))) (ETuple (EApp (EVar "findProgram") (EVar "runnable")) (EApp (EVar "findProgram") (EVar "plain"))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "could not write the fixtures"))))))))))
(DTest false "entryKind of a character device is SpecialFile" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SpecialFile"))) (EApp (EVar "entryKind") (ELit (LString "/dev/null")))))
(DTest false "entryKind of a named pipe is SpecialFile" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "SpecialFile"))) (EApp (EVar "text") (EApp (EVar "entryKind") (EVar "pipe"))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "mkfifo failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTypeSig false "pipedText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ((atom "Exec" "sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "pipedText" ((PVar "pipe") (PVar "text")) (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "sh"))) (EListLit (ELit (LString "-c")) (ELit (LString "printf '%s' \"$2\" > \"$1\" &")) (ELit (LString "sh")) (EVar "pipe") (EVar "text"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "Ok") (EVar "text"))) (arm (PVar "other") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the writer did not start: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))
(DTest false "readFile and readFileBytes of a named pipe read what was written to it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoLet false false (PVar "long") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 3000)) true)))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "three words here")))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "three words here")))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "long"))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (EVar "long"))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99))))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "abc")))) (ELam (PWild) (EApp (EVar "readFileBytes") (EVar "pipe"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "")))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pipedText") (EVar "pipe")) (ELit (LString "")))) (ELam (PWild) (EApp (EVar "readFile") (EVar "pipe")))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "mkfifo failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "sameContent of a named pipe is an InvalidInput Err and does not block" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "pipe") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "pipe")))) (DoLet false false (PVar "path") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "a.bin")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EArrayLit)) (EApp (EApp (EVar "runVerb") (ELit (LString "mkfifo"))) (EListLit (EVar "pipe")))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "pipe")) (EVar "InvalidInput")) (ELit (LString "Not a regular file"))))) (EApp (EApp (EVar "F.sameContent") (EVar "path")) (EVar "pipe")))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "replaceDurably keeps the permission bits of the file it replaces" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "kept")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writeFileMode") (EVar "target")) (ELit (LInt 420))) (ELit (LString "v1"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "kept.tmp")))) (EVar "target")) (ELit (LString "v2")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "v2")))) (EApp (EVar "readFile") (EVar "target"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 420)))) (EApp (EVar "fileMode") (EVar "target"))))))))))))
(DTest false "replaceDurably does not carry the set-user-ID bit over" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "setuid")))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "writeFileMode") (EVar "target")) (ELit (LInt 420))) (ELit (LString "v1"))) (EApp (EApp (EVar "setFileMode") (EVar "target")) (ELit (LInt 2541)))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "setuid.tmp")))) (EVar "target")) (ELit (LString "v2")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 493)))) (EApp (EVar "fileMode") (EVar "target")))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "replaceDurablyBytes writes bytes that are not UTF-8 and keeps the mode" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "bytes")))) (DoLet false false (PVar "payload") (EArrayLit (ELit (LInt 0)) (ELit (LInt 10)) (ELit (LInt 195)) (ELit (LInt 40)) (ELit (LInt 254)) (ELit (LInt 255)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writeFileMode") (EVar "target")) (ELit (LInt 420))) (ELit (LString "v1"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurablyBytes") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "bytes.tmp")))) (EVar "target")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EVar "payload")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "payload"))) (EApp (EVar "readFileBytes") (EVar "target"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 420)))) (EApp (EVar "fileMode") (EVar "target"))) (EApp (EVar "expectFalse") (EApp (EVar "fileExists") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "bytes.tmp"))))))))))))))
(DTest false "replaceDurablyBytes does not widen a leftover staged file" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "narrow")))) (DoLet false false (PVar "staged") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "narrow.tmp")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (ELit (LInt 511))) (ELit (LString "left over"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurablyBytes") (EVar "staged")) (EVar "target")) (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "readFileBytes") (EVar "target"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "ownerOnlyMode"))) (EApp (EVar "fileMode") (EVar "target"))))))))))))
(DTest false "replaceDurably creates a new file at the owner-only mode" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "target") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "new")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit LUnit))) (EApp (EApp (EApp (EVar "replaceDurably") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "new.tmp")))) (EVar "target")) (ELit (LString "v1")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "v1")))) (EApp (EVar "readFile") (EVar "target"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "ownerOnlyMode"))) (EApp (EVar "fileMode") (EVar "target"))))))))))
(DTypeSig false "buildTreeKinds" (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "buildTreeKinds" ((PVar "root")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "makeDirAll") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/dir")))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/file.txt")))) (ELit (LString "x")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/dir/inner.txt")))) (ELit (LString "i")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "file.txt")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/lnfile")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "dir")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/lndir")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "nowhere")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/dangling")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runVerb") (ELit (LString "ln"))) (EListLit (ELit (LString "-s")) (ELit (LString "..")) (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "tree/dir/up")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))))))))))))))))
(DTypeSig false "withTreeKinds" (TyFun (TyFun (TyCon "String") (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))) (TyEffect ("Exec" "IO" "FileRead" "FileWrite") None (TyCon "Expectation"))))
(DFunDef false "withTreeKinds" ((PVar "check")) (EApp (EApp (EVar "withBuilt") (EVar "buildTreeKinds")) (EVar "check")))
(DTest false "walkTree lists each entry with its kind, a link never followed" (EApp (EVar "withTreeKinds") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dir"))) (EVar "Directory")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dir/inner.txt"))) (EVar "RegularFile")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dir/up"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt"))) (EVar "RegularFile")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "lndir"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "lnfile"))) (EVar "SymbolicLink"))) (EListLit))) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "root"))))))))
(DTest false "walkTree lists the files in the order walkFilesLenient does" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PTuple (PVar "entries") (PVar "problems")) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))) (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "kind"))) (EBinOp "==" (EVar "kind") (EVar "RegularFile")))) (EVar "entries")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "fst") (EApp (EVar "walkFilesLenient") (EVar "dir")))) (EVar "files")) (EApp (EApp (EVar "expectEqual") (EListLit)) (EVar "problems")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "m.mdk")) (ELit (LString "sub")) (ELit (LString "sub/b.txt")) (ELit (LString "sub/deep")) (ELit (LString "sub/deep/d.mdk")) (ELit (LString "sub/x.mdk")) (ELit (LString "zed")) (ELit (LString "zed/e.txt"))))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "entries"))))))))))
(DTest false "walkTree asks a predicate that reads once for each entry it reaches" (EApp (EVar "withGlobTree") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "asked") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PTuple (PVar "entries") (PVar "problems")) (EApp (EApp (EVar "walkTree") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "holdsX") (EVar "asked")) (EVar "path"))))) (EVar "dir"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "m.mdk")) (ELit (LString "zed")) (ELit (LString "zed/e.txt")))) (EListLit) (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a.txt")) (ELit (LString "empty")) (ELit (LString "empty/inner")) (ELit (LString "m.mdk")) (ELit (LString "sub")) (ELit (LString "zed")) (ELit (LString "zed/e.txt")))))) (ETuple (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "entries")) (EVar "problems") (EApp (EVar "sort") (EUnOp "!" (EVar "asked"))))))))))
(DTest false "walkTree sorts a name that sorts before the slash ahead of the directory" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EMatch (EApp (EVar "buildTricky") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "rooted") (EVar "dir")) (EListLit (ELit (LString "a b")) (ELit (LString "a-d")) (ELit (LString "a.c")) (ELit (LString "a")) (ELit (LString "a/x"))))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "fst") (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))))))))))
(DTest false "walkTree does not enter a directory keep refuses" (EApp (EVar "withTreeKinds") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoLet false false (PVar "dirPath") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dir")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt"))) (EVar "RegularFile")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "lndir"))) (EVar "SymbolicLink")) (ETuple (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "lnfile"))) (EVar "SymbolicLink"))) (EListLit))) (EApp (EApp (EVar "walkTree") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "dirPath")))) (EVar "root"))))))))
(DTest false "walkTree reports no problem for a dangling link, kept or refused" (EApp (EVar "withTreeKinds") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoLet false false (PVar "broken") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "dangling")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "snd") (EApp (EApp (EVar "walkTree") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "broken")))) (EVar "root")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "snd") (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "root")))))))))))
(DTest false "walkTree never tests the root" (EApp (EVar "withTreeKinds") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "tree")))) (DoLet false false (PVar "only") (EApp (EApp (EVar "join") (EVar "root")) (ELit (LString "file.txt")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "only"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "fst") (EApp (EApp (EVar "walkTree") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "only")))) (EVar "root"))))))))))
(DTest false "walkTree of a missing root is no entries and one problem naming the root" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "absent")))) (DoExpr (EMatch (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "root")) (arm (PTuple (PList) (PList (PVar "problem"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "root"))) (EFieldAccess (EVar "problem") "subject")) (EApp (EApp (EVar "expectEqual") (EVar "NotFound")) (EFieldAccess (EVar "problem") "kind")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ENOENT"))) (EFieldAccess (EVar "problem") "code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "No such file or directory"))) (EFieldAccess (EVar "problem") "message"))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "unexpected: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))))
(DTest false "walkTree keeps a path that holds a colon and a space intact" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "x: y")))) (DoExpr (EMatch (EApp (EVar "makeDirAll") (EMethodRef "sub")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "join") (EMethodRef "sub")) (ELit (LString "a: b.txt")))) (ELit (LString "t"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "setup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EMethodRef "sub") (EVar "Directory")) (ETuple (EApp (EApp (EVar "join") (EMethodRef "sub")) (ELit (LString "a: b.txt"))) (EVar "RegularFile"))) (EListLit))) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))))))))))))
(DTest false "walkTree lists a directory it cannot read and reports it" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "closed")))) (DoExpr (EMatch (ETuple (EApp (EVar "makeDirAll") (EMethodRef "sub")) (EApp (EApp (EVar "runVerb") (ELit (LString "chmod"))) (EListLit (ELit (LString "000")) (EMethodRef "sub"))) (EApp (EApp (EVar "runVerb") (ELit (LString "id"))) (EListLit (ELit (LString "-u"))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "uid") PWild))) () (EBlock (DoLet false false (PVar "result") (EIf (EBinOp "==" (EVar "uid") (ELit (LString "0\n"))) (EVar "pass") (EMatch (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir")) (arm (PTuple (PList (PTuple (PVar "path") (PCon "Directory"))) (PList (PVar "problem"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EMethodRef "sub")) (EVar "path")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EMethodRef "sub"))) (EFieldAccess (EVar "problem") "subject")) (EApp (EApp (EVar "expectEqual") (EVar "PermissionDenied")) (EFieldAccess (EVar "problem") "kind")) (EApp (EApp (EVar "expectEqual") (ELit (LString "EACCES"))) (EFieldAccess (EVar "problem") "code"))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "unexpected: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (ELit (LString "chmod"))) (EListLit (ELit (LString "755")) (EMethodRef "sub"))) (arm (PCon "Ok" PWild) () (EVar "result")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "cleanup failed: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "setup failed"))))))))))
(DTest false "walkTree names an entry whose name is not UTF-8 as InvalidData and goes on" (EApp (EVar "withByteNamedFile") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "�")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (EApp (EApp (EVar "join") (EVar "dir")) (ELit (LString "ok.txt"))) (EVar "RegularFile"))) (EListLit (ERecordCreate "IoError" ((fa "kind" (EVar "InvalidData")) (fa "code" (ELit (LString "EILSEQ"))) (fa "subject" (EApp (EVar "Some") (EVar "bad"))) (fa "message" (ELit (LString "the name of this entry is not UTF-8, so no path names it")))))))) (EApp (EApp (EVar "walkTree") (ELam (PWild) (EVar "True"))) (EVar "dir"))))))))
