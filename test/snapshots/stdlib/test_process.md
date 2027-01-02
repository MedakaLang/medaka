# META
source_lines=788
stages=DESUGAR,MARK
# SOURCE
{- | Assertions for a test that runs a program.

   A test whose subject is a whole program (a compiler verb, a script, any
   binary) spawns it and grades what came back. `expectSpawnOk`,
   `expectSpawnFails` and `expectSpawnOkLine` grade a spawn. `medakaRoot ()`,
   `underRoot` and `medakaBin ()` locate a checkout of Medaka and its compiler,
   for the tests of Medaka itself.
   `boundedVerb` puts a time limit on one spawn, and `withScratchDir` runs a
   test body in a directory of its own and removes it afterwards.

   A test that grades a directory of `medaka test` suites reads their
   assertion counts with `testAssertionCount`, or with `testAssertionCounts`
   to run the suites side by side, and checks its roster against
   the directory with `testFileStem`, `unrosteredTestFiles` and
   `missingTestFiles`. `expectFloor` grades one count against its committed
   floor, and `mdkModuleStem` names the modules of a directory that is not
   limited to test files.

   A file using these assertions runs under `medaka test` as it stands. Under
   `medaka test --engines vm` it runs when the run is given a policy
   (`--policy <file>`) that grants what the file performs: `Exec` for a
   spawn, `FileRead` and `FileWrite` for a scratch directory. -}

import fs.{removeTree}
import env as Env
import io.{runVerb}
import json.{Json, asArray, asInt, asString, get, parse}
import list.{findMap, take, zipWith3}
import string.{
  contains,
  drop,
  endsWith,
  indexOf,
  indexOfFrom,
  join,
  lines,
  startsWith,
  stripPrefix,
  stripSuffix,
  trim,
  unwords,
}
import int as Int
import test.{Expectation(..), expectTrue, pass}

-- # Locating the tree

{- | The root of the Medaka tree under test: `MEDAKA_ROOT`, or `"."` when
   it is unset.

   Files are located through this rather than through the working
   directory, which a test does not control. -}
export
medakaRoot : Unit -> <Env "MEDAKA_ROOT"> String
medakaRoot () = Env.getOr "MEDAKA_ROOT" "."

-- | The path `rel`, relative to the tree root, resolved under `medakaRoot`.
export
underRoot : String -> <Env "MEDAKA_ROOT"> String
underRoot rel = "\{medakaRoot ()}/\{rel}"

{- | The Medaka binary to spawn: `MEDAKA`, or the binary named medaka in
   `medakaRoot ()` when it is unset.

   The default is a path, so an unset `MEDAKA` never resolves to another
   build on `PATH`. -}
export
medakaBin : Unit -> <Env "MEDAKA_ROOT", Env "MEDAKA"> String
medakaBin () = Env.getOr "MEDAKA" "\{medakaRoot ()}/medaka"

-- # Spawning

{- | The time limit `boundedVerb` puts on one spawn, in seconds.

   With a limit on each spawn, a subject that hangs fails its own row
   instead of the whole job. -}
export
spawnTimeoutSeconds : Int
spawnTimeoutSeconds = 60

{- | Runs `cmd` with `args` as `io.runVerb` does, killing it after
   `spawnTimeoutSeconds`.

   A killed spawn is an ordinary nonzero exit, not an `Err`.

   > boundedVerb "sh" ["-c", "printf hi; exit 3"]
   Ok (3, "hi", "") -}
export
boundedVerb : String ->
  List String ->
  <Exec> Result String (Int, String, String)
boundedVerb cmd args = boundedVerbSeconds spawnTimeoutSeconds cmd args

{- | `boundedVerb` with the time limit given as `secs`, for a spawn that
   needs longer than `spawnTimeoutSeconds`.

   `cmd` is looked up on `PATH` through the env command, so a command that
   does not exist reports exit 127 with env's message on stderr rather than a
   spawn that never ran. The wording of that message varies between
   systems.

   > boundedVerbSeconds 5 "sh" ["-c", "printf hi; exit 3"]
   Ok (3, "hi", "")
   > map ((c, o, e) => (c, o, e /= "")) (boundedVerbSeconds 5 "medaka-no-such-verb" [])
   Ok (127, "", True) -}
export
boundedVerbSeconds : Int ->
  String ->
  List String ->
  <Exec> Result String (Int, String, String)
boundedVerbSeconds secs cmd args =
  runVerb
    "perl"
    ([
        "-e",
        "alarm \{intToString secs}; exec @ARGV or die qq(exec: $!)",
        "env",
        cmd,
      ]
      ++ args)

{- | Runs clang on `args`, linking Boehm GC and libm, killing it after `secs`
   seconds, with `label` as the script's `$0`.

   The GC headers and library are found through the GC_PREFIX environment
   variable, then pkg-config, then Homebrew, so a test that builds C against the runtime
   does not hard-code where the collector lives. `args` carry the flags and
   sources and `-o` as they would to clang itself.

   > map ((code, _, _) => code) (buildWithGc 60 "doctest" ["--version"])
   Ok 0 -}
export
buildWithGc : Int ->
  String ->
  List String ->
  <Exec> Result String (Int, String, String)
buildWithGc secs label args =
  boundedVerbSeconds
    secs
    "sh"
    ([
        "-c",
        """
    if [ -n "${GC_PREFIX:-}" ]; then
      set -- -I"$GC_PREFIX/include" -L"$GC_PREFIX/lib" "$@"
    elif pkg-config --exists bdw-gc 2>/dev/null; then
      set -- $(pkg-config --cflags --libs-only-L bdw-gc) "$@"
    elif gc_prefix=$(brew --prefix bdw-gc 2>/dev/null) && [ -f "$gc_prefix/include/gc.h" ]; then
      set -- -I"$gc_prefix/include" -L"$gc_prefix/lib" "$@"
    fi
    exec clang "$@" -lgc -lm
    """,
        label,
      ]
      ++ args)

{- | A fresh, empty directory for a test that has to write files.

   Each call makes a new directory, so a caller that wants one directory for
   several uses binds `scratchDir ()` once and shares the result. Two
   concurrent runs of the same test do not collide. The caller owns the
   directory and removes it. Prefer `withScratchDir`, which removes it.

   > map (startsWith "/") (scratchDir ())
   Ok True -}
export
scratchDir : Unit -> <FileWrite> Result String String
scratchDir () = makeTempDir "medaka-scratch-"

{- | Runs `body` with a fresh, empty directory of its own, then removes it.

   Each call makes a new directory, so the `test` blocks of one file cannot see
   each other's files and none can delete another's workspace. Removal is
   graded: a directory that cannot be removed fails a test whose `body` passed
   rather than being left behind, and a failing `body` is reported as it failed
   and still has its directory removed. Before removal the owner is given read
   and write access to the tree and search access to its directories, so a
   `body` that leaves a mode-000 directory behind does not by itself fail the
   cleanup.

   > withScratchDir (dir => if startsWith "/" dir then Pass "abs" "abs" else Fail "relative" "abs" dir)
   Pass "" ""
   > withScratchDir (dir => expectSpawnOk "ls" [dir])
   Pass "" ""
   > withScratchDir (_ => Fail "boom" "1" "2")
   Fail "boom" "1" "2" -}
export
withScratchDir : (String -> <e> Expectation) ->
  <FileRead, FileWrite | e> Expectation
withScratchDir body = match makeTempDir "medaka-scratch-"
  Err e => Fail "could not make a scratch directory: \{e}" "a directory" "none"
  Ok dir =>
    let result = body dir
    match (result, removeTree dir)
      (Fail _ _ _, _) => result
      (Pass _ _, Ok _) => pass
      (Pass _ _, Err e) =>
        Fail "could not remove \{dir}: \{e}" "removed" "left behind"

-- # Staging a tree

{- | Makes `at` a symbolic link to `target`.

   `target` is stored as written, so a relative `target` is read from the
   directory `at` lies in, and it need not exist. `at` must not exist: a path
   that exists, whether a file, a directory or a link to either, is an `Err`
   (`EEXIST`), and so is an `at` in a directory that is not there. A `target`
   or `at` that begins with `-` is a path like any other.

   > withScratchDir (dir => if makeSymlink "t" "\{dir}/l" == Ok () then Pass "linked" "linked" else Fail "no link" "linked" "none")
   Pass "" ""
   > withScratchDir (dir => if makeSymlink "-x" "\{dir}/l" == Ok () then expectTrue (readLink "\{dir}/l" == Ok "-x") else Fail "no link" "linked" "none")
   Pass "" ""
   > withScratchDir (dir => expectTrue (isErr (makeSymlink "t" dir)))
   Pass "" ""
   > withScratchDir (dir => expectTrue (makeSymlink dir "\{dir}/l" == Ok () && isErr (makeSymlink "t" "\{dir}/l")))
   Pass "" ""
   > withScratchDir (dir => expectTrue (isOk (writeFile "\{dir}/f" "") && isErr (makeSymlink "t" "\{dir}/f")))
   Pass "" ""
   > withScratchDir (dir => expectTrue (isErr (makeSymlink "t" "\{dir}/no/such/l")))
   Pass "" "" -}
export
makeSymlink : String -> String -> <FileWrite, FileLink> Result String Unit
makeSymlink target at = createSymlink target at

-- # Grading a spawn

{- | Passes when running `cmd` with `args` exits 0.

   Output is not graded. The failure message carries stdout and stderr
   concatenated.

   > expectSpawnOk "true" []
   Pass "exit 0" "exit 0"
   > expectSpawnOk "false" []
   Fail "`false` exited 1: \"\"" "exit 0" "exit 1" -}
export
expectSpawnOk : (cmd : String) -> List String -> <Exec cmd> Expectation
expectSpawnOk cmd args =
  let line = unwords (cmd :: args)
  match runVerb cmd args
    Err e => Fail "could not run `\{line}`: \{e}" "exit 0" "no spawn"
    Ok (code, out, err) =>
      let a = "exit \{intToString code}"
      if code == 0 then
        Pass "exit 0" a
      else
        Fail
          "`\{line}` exited \{intToString code}: \{debug (out ++ err)}"
          "exit 0"
          a

{- | Passes when running `cmd` with `args` exits nonzero and its output
   contains `needle`.

   Both conditions are required: exit 0 fails whatever was printed, and a
   nonzero exit whose output lacks `needle` fails naming what was printed.
   `needle` is matched against stdout and stderr concatenated.

   > expectSpawnFails "sh" ["-c", "exit 3"] ""
   Pass "nonzero exit, output containing \"\"" "exit 3, output \"\""
   > expectSpawnFails "true" [] "boom"
   Fail "`true` exited 0, expected it to fail" "nonzero exit, output containing \"boom\"" "exit 0, output \"\"" -}
export
expectSpawnFails : (cmd : String) ->
  List String ->
  String ->
  <Exec cmd> Expectation
expectSpawnFails cmd args needle =
  let line = unwords (cmd :: args)
  let want = "nonzero exit, output containing \{debug needle}"
  match runVerb cmd args
    Err e => Fail "could not run `\{line}`: \{e}" want "no spawn"
    Ok (code, out, err) =>
      let text = out ++ err
      let got = "exit \{intToString code}, output \{debug text}"
      if code == 0 then
        Fail "`\{line}` exited 0, expected it to fail" want got
      else if contains needle text then
        Pass want got
      else
        Fail
          "`\{line}` exited \{intToString code} but its output does not contain \{debug needle}: \{debug text}"
          want
          got

{- | Passes when running `cmd` with `args` exits nonzero and its output
   contains every string in `needles`.

   The strings may occur in any order and on different lines, and are
   matched against stdout and stderr concatenated. An empty `needles` list
   grades the exit code alone. To require the strings on one line, grade
   the captured output with `test.expectLineContainsAll`.

   > expectSpawnFailsAll "sh" ["-c", "printf alpha-beta; exit 3"] ["alpha", "beta"]
   Pass "nonzero exit, output containing [\"alpha\", \"beta\"]" "exit 3, output \"alpha-beta\""
   > expectSpawnFailsAll "sh" ["-c", "printf alpha; exit 3"] ["alpha", "beta"]
   Fail "`sh -c printf alpha; exit 3` exited 3 but its output does not contain \"beta\": \"alpha\"" "nonzero exit, output containing [\"alpha\", \"beta\"]" "exit 3, output \"alpha\""
   > expectSpawnFailsAll "true" [] ["alpha"]
   Fail "`true` exited 0, expected it to fail" "nonzero exit, output containing [\"alpha\"]" "exit 0, output \"\"" -}
export
expectSpawnFailsAll : (cmd : String) ->
  List String ->
  List String ->
  <Exec cmd> Expectation
expectSpawnFailsAll cmd args needles =
  let line = unwords (cmd :: args)
  let want = "nonzero exit, output containing \{debug needles}"
  match runVerb cmd args
    Err e => Fail "could not run `\{line}`: \{e}" want "no spawn"
    Ok (code, out, err) =>
      let text = out ++ err
      let got = "exit \{intToString code}, output \{debug text}"
      if code == 0 then
        Fail "`\{line}` exited 0, expected it to fail" want got
      else match filter (n => not (contains n text)) needles
        [] => Pass want got
        missing :: _ =>
          Fail
            "`\{line}` exited \{intToString code} but its output does not contain \{debug missing}: \{debug text}"
            want
            got

{- | Passes when running `cmd` with `args` exits 0 and one whole line of its
   output equals `wantLine`.

   A line that merely contains `wantLine` does not match. Lines are taken
   from stdout and stderr concatenated, with a trailing carriage return
   removed.

   > expectSpawnOkLine "echo" ["hi"] "hi"
   Pass "exit 0, output with a line \"hi\"" "exit 0, output \"hi\\n\""
   > expectSpawnOkLine "echo" ["said hi"] "hi"
   Fail "`echo said hi` exited 0 but no output line equals \"hi\": \"said hi\\n\"" "exit 0, output with a line \"hi\"" "exit 0, output \"said hi\\n\"" -}
export
expectSpawnOkLine : (cmd : String) ->
  List String ->
  String ->
  <Exec cmd> Expectation
expectSpawnOkLine cmd args wantLine =
  let line = unwords (cmd :: args)
  let want = "exit 0, output with a line \{debug wantLine}"
  match runVerb cmd args
    Err e => Fail "could not run `\{line}`: \{e}" want "no spawn"
    Ok (code, out, err) =>
      let text = out ++ err
      let got = "exit \{intToString code}, output \{debug text}"
      if code /= 0 then
        Fail
          "`\{line}` exited \{intToString code}, expected 0: \{debug text}"
          want
          got
      else if elem wantLine (lines text) then
        Pass want got
      else
        Fail
          "`\{line}` exited 0 but no output line equals \{debug wantLine}: \{debug text}"
          want
          got

-- # Grading a directory of suites

{- | The stem of a `*_test.mdk` file name, or `None` when `name` is not one.

   > testFileStem "expr_test.mdk"
   Some "expr_test"
   > testFileStem "expr.mdk"
   None -}
export
testFileStem : String -> Option String
testFileStem name =
  if endsWith "_test.mdk" name then stripSuffix ".mdk" name else None

{- | The module name of a `.mdk` file name, or `None` when `name` is not one.

   Unlike `testFileStem` it accepts every Medaka module, so a `*_test.mdk`
   sibling is named by its full stem.

   > mdkModuleStem "set.mdk"
   Some "set"
   > mdkModuleStem "set_test.mdk"
   Some "set_test"
   > mdkModuleStem "set.lextok.golden"
   None -}
export
mdkModuleStem : String -> Option String
mdkModuleStem name = stripSuffix ".mdk" name

{- | Passes when `counted`, the result of `testAssertionCount` for the suite
   `label`, is `Ok` of at least `floor`.

   A count below `floor` fails naming `label` and both numbers, so a suite
   that silently stopped discovering its tests is not read as green. An `Err`
   fails with its own text, so a suite that failed to spawn, exited nonzero or
   reported unparseable output is never mistaken for a count that merely fell
   short.

   > expectFloor "s/a.mdk" 3 (Ok 5)
   Pass ">= 3 assertions" "5 assertions"
   > expectFloor "s/a.mdk" 3 (Err "boom")
   Fail "boom" ">= 3 assertions" "spawn/run/parse error"
   > expectFloor "s/a.mdk" 3 (Ok 2)
   Fail "s/a.mdk — only 2 assertions ran, expected >= 3 (vacuous-green guard: discovery may have silently stopped finding tests)" ">= 3 assertions" "2 assertions" -}
export
expectFloor : String -> Int -> Result String Int -> Expectation
expectFloor label floor counted =
  let want = ">= \{intToString floor} assertions"
  match counted
    Err e => Fail e want "spawn/run/parse error"
    Ok ran =>
      let got = "\{intToString ran} assertions"
      if ran >= floor then
        Pass want got
      else
        Fail
          "\{label} — only \{intToString ran} assertions ran, expected >= \{intToString floor} (vacuous-green guard: discovery may have silently stopped finding tests)"
          want
          got

-- How much of a failed spawn's captured output a failure message carries,
-- in characters. A failing `medaka test --json` run can emit tens of
-- kilobytes; the tail is kept because that is where a runner prints what
-- failed.
failureOutputTailChars : Int
failureOutputTailChars = 2000

{- | The last `limit` characters of `text`, prefixed with a count of what was
   dropped when anything was.

   > outputTailOf 3 "abcdef"
   "[3 earlier characters omitted] def"
   > outputTailOf 6 "abcdef"
   "abcdef" -}
outputTailOf : Int -> String -> String
outputTailOf limit text =
  let extra = stringLength text - limit
  if extra <= 0 then
    text
  else
    "[\{intToString extra} earlier characters omitted] \{drop extra text}"

-- The most failing rows a failure message lists, and the most characters of
-- each text it gives of one.
failingRowsShown : Int
failingRowsShown = 5

rowTextChars : Int
rowTextChars = 400

{- | The rows of the `medaka test --json` report `out` that did not pass, one
   text each: the row's line and name, its message and what it compared. Empty
   when `out` is not such a report.

   A row held by a known failure is not listed. A file that was refused before
   any row ran has its error instead.

   > failingRows "{\"doctests\":{\"examples\":[{\"line\":3,\"input\":\"f 1\",\"status\":\"fail\",\"expected\":\"1\",\"actual\":\"2\"}]},\"properties\":[],\"tests\":[{\"name\":\"a\",\"line\":7,\"status\":\"pass\"},{\"name\":\"b\",\"line\":9,\"status\":\"error\",\"detail\":\"boom\"}]}"
   ["line 3: f 1: expected \"1\", actual \"2\"", "line 9: b: \"boom\""]
   > failingRows "{\"typeError\":\"no\"}"
   ["\"no\""]
   > failingRows "not a report"
   [] -}
failingRows : String -> List String
failingRows out = match parse out
  Err _ => []
  Ok report =>
    let examples = option [] (rowsAt "examples") (get "doctests" report)
    let rows = examples ++ rowsAt "properties" report ++ rowsAt "tests" report
    map shownText (toList (textAt "typeError" report))
      ++ map shownRow (filter rowFailed rows)

rowsAt : String -> Json -> List Json
rowsAt field json = match flatMap asArray (get field json)
  Some rows => toList rows
  None => []

textAt : String -> Json -> Option String
textAt field json = flatMap asString (get field json)

rowFailed : Json -> Bool
rowFailed row = not (elem (textAt "status" row) [Some "pass", Some "known-red"])

shownRow : Json -> String
shownRow row =
  let place = match flatMap asInt (get "line" row)
    Some line => ["line \{intToString line}"]
    None => []
  let name = toList (orElse (textAt "input" row) (textAt "name" row))
  let compared = match (textAt "expected" row, textAt "actual" row)
    (Some want, Some got) if (want, got) /= ("", "") =>
      ["expected \{shownText want}, actual \{shownText got}"]
    _ => []
  let detail = map shownText (toList (textAt "detail" row))
  join ": " (place ++ name ++ detail ++ compared)

shownText : String -> String
shownText text =
  let extra = stringLength text - rowTextChars
  if extra <= 0 then
    debug text
  else
    "\{debug (stringSlice 0 rowTextChars text)} [\{intToString extra} later characters omitted]"

-- The failing rows of a report ahead of its tail, which holds only the rows
-- that come last in the file.
failureReport : String -> String -> String
failureReport out err =
  let tail = debug (outputTail (out ++ err))
  match failingRows out
    [] => tail
    rows =>
      let more = length rows - failingRowsShown
      let rest =
        if more > 0 then ["\{intToString more} more did not pass"] else []
      join
        "\n  "
        (["the rows that did not pass:"]
          ++ take failingRowsShown rows
          ++ rest
          ++ ["the end of the output: \{tail}"])

-- | `outputTailOf` at the ceiling a failure message carries.
outputTail : String -> String
outputTail text = outputTailOf failureOutputTailChars text

{- | The number of assertions `medaka test --json` reports as passed for the
   suite at `path`, or `Err` naming what went wrong.

   `extraArgs` are passed to `medaka test` before the path, so a suite that
   needs the compiled engine is spawned with `["--native"]`. A suite that
   exits nonzero is an `Err`, never a smaller count. The `Err` for a
   failing run names the rows that did not pass, then carries the tail of its
   output. -}
export
testAssertionCount : String ->
  List String ->
  <Exec, Env "MEDAKA_ROOT", Env "MEDAKA"> Result String Int
testAssertionCount path extraArgs =
  let bin = medakaBin ()
  let args = assertionCountArgs path extraArgs
  gradeAssertionCount bin path args (runVerb bin args)

{- | `testAssertionCount` for every `(path, extraArgs)` row, with the suites
   run side by side.

   Each element is what `testAssertionCount` returns for that row, in the
   same order, with the same error text. At most `MEDAKA_TEST_JOBS` suites
   run at once when that is a positive integer, otherwise at most the number
   of available processors, or 4 when that cannot be read.

   > testAssertionCounts [("no-such-suite.mdk", [])] == [testAssertionCount "no-such-suite.mdk" []]
   True -}
export
testAssertionCounts : List (String, List String) ->
  <Exec, Env "MEDAKA_ROOT", Env "MEDAKA", Env "MEDAKA_TEST_JOBS"> List (Result String Int)
testAssertionCounts rows =
  let bin = medakaBin ()
  let argvs = map ((path, extraArgs) => assertionCountArgs path extraArgs) rows
  let spawned = runCommandBatch bin (testJobs ()) argvs
  zipWith3
    ((path, _) args run =>
      gradeAssertionCount bin path args (mapErr (e => "\{bin}: \{e}") run))
    rows
    argvs
    spawned

{- | How many `medaka test` runs start at once, in `testAssertionCounts` and
   for the per-file children of `medaka test <dir>`, and the batch width of
   every fixture sweep in test/compiler_cli_test_support.mdk:
   `MEDAKA_TEST_JOBS` when it is a positive integer, otherwise the number of
   processors available to the process (nproc, else getconf), or 4 when
   that cannot be read.

   > testJobs () > 0
   True -}
export
testJobs : Unit -> <Exec, Env "MEDAKA_TEST_JOBS"> Int
testJobs () = match getEnv "MEDAKA_TEST_JOBS" |> flatMap Int.parse
  Some n if n > 0 => n
  _ => onlineProcessors ()

-- The processors this process may run on (`nproc` honours affinity masks and
-- cgroup quotas), else the online count, else 4.
onlineProcessors : Unit -> <Exec> Int
onlineProcessors () =
  findMap
      ((cmd, args) => cpuCountFrom cmd args)
      [("nproc", []), ("getconf", ["_NPROCESSORS_ONLN"])]
    |> optionOr 4

cpuCountFrom : String -> List String -> <Exec> Option Int
cpuCountFrom cmd args = match runVerb cmd args
  Ok (0, out, _) => match Int.parse (trim out)
    Some n if n > 0 => Some n
    _ => None
  _ => None

-- The `medaka test` arguments that report the suite at `path` as JSON.
assertionCountArgs : String -> List String -> List String
assertionCountArgs path extraArgs = ["test"] ++ extraArgs ++ [path, "--json"]

-- Grades one `medaka test --json` run of the suite at `path`, made by
-- running `bin` with `args`, as `testAssertionCount` reports it.
gradeAssertionCount : String ->
  String ->
  List String ->
  Result String (Int, String, String) ->
  Result String Int
gradeAssertionCount bin path args spawned =
  let line = unwords (bin :: args)
  match spawned
    Err e => Err "could not run `\{line}`: \{e}"
    Ok (code, out, err) =>
      if code /= 0 then
        Err
          "`\{line}` exited \{intToString code} — an assertion failed, or the file did not run: \{failureReport out err}"
      else match parse out
        Err e => Err "\{path}: --json output did not parse: \{e}"
        Ok j => match get "summary" j
          None => Err "\{path}: no \"summary\" in --json output"
          Some summary => match get "passed" summary
            None => Err "\{path}: no \"summary.passed\" in --json output"
            Some p => match asInt p
              None => Err "\{path}: \"summary.passed\" is not an integer"
              Some n => Ok n

{- | The units `namer` finds among `entries` that are absent from `known`.

   `namer` turns a directory entry into the name a roster spells, or `None`
   for an entry that is not a unit, which is skipped.

   > unrosteredUnits testFileStem ["a_test"] ["a_test.mdk", "b_test.mdk", "readme.md"]
   ["b_test"] -}
export
unrosteredUnits : (String -> Option String) ->
  List String ->
  List String ->
  List String
unrosteredUnits namer known entries =
  filter (n => not (elem n known)) (filterMap namer entries)

{- | The names in `wanted` for which `namer` finds no entry in `entries`.

   The complement of `unrosteredUnits`: it reports a roster row naming a
   unit that is no longer present. Both functions take the roster before
   the entries.

   > missingUnits testFileStem ["a_test", "b_test"] ["a_test.mdk"]
   ["b_test"] -}
export
missingUnits : (String -> Option String) ->
  List String ->
  List String ->
  List String
missingUnits namer wanted entries =
  let present = filterMap namer entries
  filter (n => not (elem n present)) wanted

{- | The `*_test.mdk` stems in `dir` that are absent from `known`.

   `known` is the roster plus any exemptions, so an empty result means every
   test file in `dir` is accounted for. -}
export
unrosteredTestFiles : String ->
  List String ->
  <FileRead> Result String (List String)
unrosteredTestFiles dir known = match listDir dir
  Err e => Err "could not list: \{e}"
  Ok names => Ok (unrosteredUnits testFileStem known names)

{- | The stems in `wanted` that name no `*_test.mdk` file in `dir`.

   Reports a roster row whose file is no longer present. -}
export
missingTestFiles : String ->
  List String ->
  <FileRead> Result String (List String)
missingTestFiles dir wanted = match listDir dir
  Err e => Err "could not list: \{e}"
  Ok names => Ok (missingUnits testFileStem wanted names)

-- # Grading a floor roster against its own `test` blocks

-- The opening text of a floor-assertion title, `test "`. `ungradedRosterRows`
-- reads a roster module's own source for titles of this shape, so the shape
-- is spelled once here rather than kept as a second list beside the blocks.
floorTitleOpen : String
floorTitleOpen = "test \""

-- The text a floor-assertion title puts after the unit's name. What follows
-- it is prose, and may repeat the number of the roster row.
floorTitleMid : String
floorTitleMid = ".mdk executed "

-- | The unit a floor-assertion title on `line` claims, given the path
-- prefix that roster's titles are spelled with, or `None` for any other
-- line.
titledFloorName : String -> String -> Option String
titledFloorName titlePrefix line = do
  rest <- stripPrefix (floorTitleOpen ++ titlePrefix) line
  map (i => stringSlice 0 i rest) (indexOf floorTitleMid rest)

-- | The unit a grading call on `line` actually passes, given the call's
-- opening text up to that argument's quote, or `None` for any other line.
gradedFloorName : String -> String -> Option String
gradedFloorName callOpen line = do
  i <- indexOf callOpen line
  let nameStart = i + stringLength callOpen
  map (j => stringSlice nameStart j line) (indexOfFrom nameStart "\"" line)

-- | The unit graded by the body following a title line: the lines up to the
-- next top-level `test` declaration, so a block that grades nothing cannot
-- borrow the following block's call.
gradedFloorAfter : String -> List String -> Option String
gradedFloorAfter _ [] = None
gradedFloorAfter callOpen (line :: rest) = match stripPrefix floorTitleOpen line
  Some _ => None
  None => match gradedFloorName callOpen line
    Some graded => Some graded
    None => gradedFloorAfter callOpen rest

-- Every floor-assertion title in `sourceLines`, paired with the unit the
-- block's own body grades. The title is prose and the argument is the lookup
-- key, so the two can disagree; a disagreeing block leaves the titled row's
-- floor unapplied while the row still reads as covered.
floorBlockPairs : String ->
  String ->
  List String ->
  List (String, Option String)
floorBlockPairs titlePrefix callOpen xs0 = go xs0
  where
    go [] = []
    go (line :: rest) = match titledFloorName titlePrefix line
      None => go rest
      Some titled => match gradedFloorName callOpen line
        Some graded => (titled, Some graded) :: go rest
        None => (titled, gradedFloorAfter callOpen rest) :: go rest

floorPairAgrees : (String, Option String) -> Bool
floorPairAgrees (titled, Some graded) = titled == graded
floorPairAgrees (_, None) = False

{- | The names in `roster` that no `test` block in `sourceLines` both names
   in its title and grades in its body.

   `titlePrefix` is the path prefix the titles are spelled with, such as
   `"stdlib/"`, and `callOpen` is the grading call's opening text up to the
   quote of its name argument, such as `"floorExpectation \""`.
   `sourceLines` is the roster module's own source, read with
   `fs.readLines`. A block whose title and grading call name different
   units counts for neither; `disagreeingFloorBlocks` reports those. The
   roster comes before the scanned lines, as in `unrosteredUnits`.

   > ungradedRosterRows "s/" "grade \"" ["a", "b"] ["test \"s/a.mdk executed >= 1 assertions\" = grade \"a\""]
   ["b"] -}
export
ungradedRosterRows : String ->
  String ->
  List String ->
  List String ->
  List String
ungradedRosterRows titlePrefix callOpen roster sourceLines =
  let pairs = floorBlockPairs titlePrefix callOpen sourceLines
  let graded = map fst (filter floorPairAgrees pairs)
  filter (n => not (elem n graded)) roster

-- | A disagreeing block rendered as `<name its title claims> -> <name its
-- body grades>`.
renderFloorDisagreement : (String, Option String) -> String
renderFloorDisagreement (titled, None) = "\{titled} -> grades nothing"
renderFloorDisagreement (titled, Some graded) = "\{titled} -> \{graded}"

{- | The blocks in `sourceLines` whose title and grading call name different
   units, each rendered as `<titled> -> <graded>`.

   A block that grades nothing renders as `<titled> -> grades nothing`.
   `ungradedRosterRows` reports the rows such a block leaves ungraded.

   > disagreeingFloorBlocks "s/" "grade \"" ["test \"s/a.mdk executed >= 1 assertions\" = grade \"b\""]
   ["a -> b"] -}
export
disagreeingFloorBlocks : String -> String -> List String -> List String
disagreeingFloorBlocks titlePrefix callOpen sourceLines =
  map
    renderFloorDisagreement
    (filter
      (pair => not (floorPairAgrees pair))
      (floorBlockPairs titlePrefix callOpen sourceLines))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "removeTree" false))))
(DUse false (UseAlias ("env") "Env"))
(DUse false (UseGroup ("io") ((mem "runVerb" false))))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "asArray" false) (mem "asInt" false) (mem "asString" false) (mem "get" false) (mem "parse" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "take" false) (mem "zipWith3" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "drop" false) (mem "endsWith" false) (mem "indexOf" false) (mem "indexOfFrom" false) (mem "join" false) (mem "lines" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false) (mem "unwords" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("test") ((mem "Expectation" true) (mem "expectTrue" false) (mem "pass" false))))
(DTypeSig true "medakaRoot" (TyFun (TyCon "Unit") (TyEffect ((atom "Env" "MEDAKA_ROOT")) None (TyCon "String"))))
(DFunDef false "medakaRoot" ((PLit LUnit)) (EApp (EApp (EVar "Env.getOr") (ELit (LString "MEDAKA_ROOT"))) (ELit (LString "."))))
(DTypeSig true "underRoot" (TyFun (TyCon "String") (TyEffect ((atom "Env" "MEDAKA_ROOT")) None (TyCon "String"))))
(DFunDef false "underRoot" ((PVar "rel")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "medakaRoot") (ELit LUnit)))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ""))))
(DTypeSig true "medakaBin" (TyFun (TyCon "Unit") (TyEffect ((atom "Env" "MEDAKA_ROOT") (atom "Env" "MEDAKA")) None (TyCon "String"))))
(DFunDef false "medakaBin" ((PLit LUnit)) (EApp (EApp (EVar "Env.getOr") (ELit (LString "MEDAKA"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "medakaRoot") (ELit LUnit)))) (ELit (LString "/medaka")))))
(DTypeSig true "spawnTimeoutSeconds" (TyCon "Int"))
(DFunDef false "spawnTimeoutSeconds" () (ELit (LInt 60)))
(DTypeSig true "boundedVerb" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "boundedVerb" ((PVar "cmd") (PVar "args")) (EApp (EApp (EApp (EVar "boundedVerbSeconds") (EVar "spawnTimeoutSeconds")) (EVar "cmd")) (EVar "args")))
(DTypeSig true "boundedVerbSeconds" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "boundedVerbSeconds" ((PVar "secs") (PVar "cmd") (PVar "args")) (EApp (EApp (EVar "runVerb") (ELit (LString "perl"))) (EBinOp "++" (EListLit (ELit (LString "-e")) (EBinOp "++" (EBinOp "++" (ELit (LString "alarm ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "secs")))) (ELit (LString "; exec @ARGV or die qq(exec: $!)"))) (ELit (LString "env")) (EVar "cmd")) (EVar "args"))))
(DTypeSig true "buildWithGc" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "buildWithGc" ((PVar "secs") (PVar "label") (PVar "args")) (EApp (EApp (EApp (EVar "boundedVerbSeconds") (EVar "secs")) (ELit (LString "sh"))) (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "if [ -n \"${GC_PREFIX:-}\" ]; then\n  set -- -I\"$GC_PREFIX/include\" -L\"$GC_PREFIX/lib\" \"$@\"\nelif pkg-config --exists bdw-gc 2>/dev/null; then\n  set -- $(pkg-config --cflags --libs-only-L bdw-gc) \"$@\"\nelif gc_prefix=$(brew --prefix bdw-gc 2>/dev/null) && [ -f \"$gc_prefix/include/gc.h\" ]; then\n  set -- -I\"$gc_prefix/include\" -L\"$gc_prefix/lib\" \"$@\"\nfi\nexec clang \"$@\" -lgc -lm\n")) (EVar "label")) (EVar "args"))))
(DTypeSig true "scratchDir" (TyFun (TyCon "Unit") (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "scratchDir" ((PLit LUnit)) (EApp (EVar "makeTempDir") (ELit (LString "medaka-scratch-"))))
(DTypeSig true "withScratchDir" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Expectation"))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Expectation"))))
(DFunDef false "withScratchDir" ((PVar "body")) (EMatch (EApp (EVar "makeTempDir") (ELit (LString "medaka-scratch-"))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not make a scratch directory: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "a directory"))) (ELit (LString "none")))) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "body") (EVar "dir"))) (DoExpr (EMatch (ETuple (EVar "result") (EApp (EVar "removeTree") (EVar "dir"))) (arm (PTuple (PCon "Fail" PWild PWild PWild) PWild) () (EVar "result")) (arm (PTuple (PCon "Pass" PWild PWild) (PCon "Ok" PWild)) () (EVar "pass")) (arm (PTuple (PCon "Pass" PWild PWild) (PCon "Err" (PVar "e"))) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not remove ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "removed"))) (ELit (LString "left behind"))))))))))
(DTypeSig true "makeSymlink" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileWrite" "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "makeSymlink" ((PVar "target") (PVar "at")) (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "at")))
(DTypeSig true "expectSpawnOk" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "cmd"))) None (TyCon "Expectation")))))
(DFunDef false "expectSpawnOk" ((PVar "cmd") (PVar "args")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "cmd") (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "exit 0"))) (ELit (LString "no spawn")))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PVar "a") (EBinOp "++" (EBinOp "++" (ELit (LString "exit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EVar "Pass") (ELit (LString "exit 0"))) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EBinOp "++" (EVar "out") (EVar "err"))))) (ELit (LString "")))) (ELit (LString "exit 0"))) (EVar "a"))))))))))
(DTypeSig true "expectSpawnFails" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Exec" (name "cmd"))) None (TyCon "Expectation"))))))
(DFunDef false "expectSpawnFails" ((PVar "cmd") (PVar "args") (PVar "needle")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "cmd") (EVar "args")))) (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString "nonzero exit, output containing ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "needle")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "want")) (ELit (LString "no spawn")))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PVar "text") (EBinOp "++" (EVar "out") (EVar "err"))) (DoLet false false (PVar "got") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", output "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "text")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited 0, expected it to fail")))) (EVar "want")) (EVar "got")) (EIf (EApp (EApp (EVar "contains") (EVar "needle")) (EVar "text")) (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "got")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString " but its output does not contain "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "needle")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "text")))) (ELit (LString "")))) (EVar "want")) (EVar "got")))))))))))
(DTypeSig true "expectSpawnFailsAll" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "cmd"))) None (TyCon "Expectation"))))))
(DFunDef false "expectSpawnFailsAll" ((PVar "cmd") (PVar "args") (PVar "needles")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "cmd") (EVar "args")))) (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString "nonzero exit, output containing ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "needles")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "want")) (ELit (LString "no spawn")))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PVar "text") (EBinOp "++" (EVar "out") (EVar "err"))) (DoLet false false (PVar "got") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", output "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "text")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited 0, expected it to fail")))) (EVar "want")) (EVar "got")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "text"))))) (EVar "needles")) (arm (PList) () (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "got"))) (arm (PCons (PVar "missing") PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString " but its output does not contain "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "missing")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "text")))) (ELit (LString "")))) (EVar "want")) (EVar "got"))))))))))))
(DTypeSig true "expectSpawnOkLine" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Exec" (name "cmd"))) None (TyCon "Expectation"))))))
(DFunDef false "expectSpawnOkLine" ((PVar "cmd") (PVar "args") (PVar "wantLine")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "cmd") (EVar "args")))) (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString "exit 0, output with a line ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "wantLine")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "want")) (ELit (LString "no spawn")))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PVar "text") (EBinOp "++" (EVar "out") (EVar "err"))) (DoLet false false (PVar "got") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", output "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "text")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", expected 0: "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "text")))) (ELit (LString "")))) (EVar "want")) (EVar "got")) (EIf (EApp (EApp (EVar "elem") (EVar "wantLine")) (EApp (EVar "lines") (EVar "text"))) (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "got")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited 0 but no output line equals "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "wantLine")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "text")))) (ELit (LString "")))) (EVar "want")) (EVar "got")))))))))))
(DTypeSig true "testFileStem" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "testFileStem" ((PVar "name")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "name")) (EVar "None")))
(DTypeSig true "mdkModuleStem" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "mdkModuleStem" ((PVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "name")))
(DTypeSig true "expectFloor" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")) (TyCon "Expectation")))))
(DFunDef false "expectFloor" ((PVar "label") (PVar "floor") (PVar "counted")) (EBlock (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString ">= ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "floor")))) (ELit (LString " assertions")))) (DoExpr (EMatch (EVar "counted") (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EVar "e")) (EVar "want")) (ELit (LString "spawn/run/parse error")))) (arm (PCon "Ok" (PVar "ran")) () (EBlock (DoLet false false (PVar "got") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " assertions")))) (DoExpr (EIf (EBinOp ">=" (EVar "ran") (EVar "floor")) (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "got")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " — only "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " assertions ran, expected >= "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "floor")))) (ELit (LString " (vacuous-green guard: discovery may have silently stopped finding tests)")))) (EVar "want")) (EVar "got"))))))))))
(DTypeSig false "failureOutputTailChars" (TyCon "Int"))
(DFunDef false "failureOutputTailChars" () (ELit (LInt 2000)))
(DTypeSig false "outputTailOf" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "outputTailOf" ((PVar "limit") (PVar "text")) (EBlock (DoLet false false (PVar "extra") (EBinOp "-" (EApp (EVar "stringLength") (EVar "text")) (EVar "limit"))) (DoExpr (EIf (EBinOp "<=" (EVar "extra") (ELit (LInt 0))) (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "extra")))) (ELit (LString " earlier characters omitted] "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "drop") (EVar "extra")) (EVar "text")))) (ELit (LString "")))))))
(DTypeSig false "failingRowsShown" (TyCon "Int"))
(DFunDef false "failingRowsShown" () (ELit (LInt 5)))
(DTypeSig false "rowTextChars" (TyCon "Int"))
(DFunDef false "rowTextChars" () (ELit (LInt 400)))
(DTypeSig false "failingRows" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failingRows" ((PVar "out")) (EMatch (EApp (EVar "parse") (EVar "out")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "report")) () (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "rowsAt") (ELit (LString "examples")))) (EApp (EApp (EVar "get") (ELit (LString "doctests"))) (EVar "report")))) (DoLet false false (PVar "rows") (EBinOp "++" (EBinOp "++" (EVar "examples") (EApp (EApp (EVar "rowsAt") (ELit (LString "properties"))) (EVar "report"))) (EApp (EApp (EVar "rowsAt") (ELit (LString "tests"))) (EVar "report")))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "shownText")) (EApp (EVar "toList") (EApp (EApp (EVar "textAt") (ELit (LString "typeError"))) (EVar "report")))) (EApp (EApp (EVar "map") (EVar "shownRow")) (EApp (EApp (EVar "filter") (EVar "rowFailed")) (EVar "rows")))))))))
(DTypeSig false "rowsAt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "rowsAt" ((PVar "field") (PVar "json")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "asArray")) (EApp (EApp (EVar "get") (EVar "field")) (EVar "json"))) (arm (PCon "Some" (PVar "rows")) () (EApp (EVar "toList") (EVar "rows"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "textAt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textAt" ((PVar "field") (PVar "json")) (EApp (EApp (EVar "flatMap") (EVar "asString")) (EApp (EApp (EVar "get") (EVar "field")) (EVar "json"))))
(DTypeSig false "rowFailed" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "rowFailed" ((PVar "row")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EApp (EApp (EVar "textAt") (ELit (LString "status"))) (EVar "row"))) (EListLit (EApp (EVar "Some") (ELit (LString "pass"))) (EApp (EVar "Some") (ELit (LString "known-red")))))))
(DTypeSig false "shownRow" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "shownRow" ((PVar "row")) (EBlock (DoLet false false (PVar "place") (EMatch (EApp (EApp (EVar "flatMap") (EVar "asInt")) (EApp (EApp (EVar "get") (ELit (LString "line"))) (EVar "row"))) (arm (PCon "Some" (PVar "line")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "name") (EApp (EVar "toList") (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "textAt") (ELit (LString "input"))) (EVar "row"))) (EApp (EApp (EVar "textAt") (ELit (LString "name"))) (EVar "row"))))) (DoLet false false (PVar "compared") (EMatch (ETuple (EApp (EApp (EVar "textAt") (ELit (LString "expected"))) (EVar "row")) (EApp (EApp (EVar "textAt") (ELit (LString "actual"))) (EVar "row"))) (arm (PTuple (PCon "Some" (PVar "want")) (PCon "Some" (PVar "got"))) ((GBool (EBinOp "/=" (ETuple (EVar "want") (EVar "got")) (ETuple (ELit (LString "")) (ELit (LString "")))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EApp (EVar "shownText") (EVar "want")))) (ELit (LString ", actual "))) (EApp (EVar "$core.display") (EApp (EVar "shownText") (EVar "got")))) (ELit (LString ""))))) (arm PWild () (EListLit)))) (DoLet false false (PVar "detail") (EApp (EApp (EVar "map") (EVar "shownText")) (EApp (EVar "toList") (EApp (EApp (EVar "textAt") (ELit (LString "detail"))) (EVar "row"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString ": "))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "place") (EVar "name")) (EVar "detail")) (EVar "compared"))))))
(DTypeSig false "shownText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shownText" ((PVar "text")) (EBlock (DoLet false false (PVar "extra") (EBinOp "-" (EApp (EVar "stringLength") (EVar "text")) (EVar "rowTextChars"))) (DoExpr (EIf (EBinOp "<=" (EVar "extra") (ELit (LInt 0))) (EApp (EVar "debug") (EVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "rowTextChars")) (EVar "text"))))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "extra")))) (ELit (LString " later characters omitted]")))))))
(DTypeSig false "failureReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "failureReport" ((PVar "out") (PVar "err")) (EBlock (DoLet false false (PVar "tail") (EApp (EVar "debug") (EApp (EVar "outputTail") (EBinOp "++" (EVar "out") (EVar "err"))))) (DoExpr (EMatch (EApp (EVar "failingRows") (EVar "out")) (arm (PList) () (EVar "tail")) (arm (PVar "rows") () (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "length") (EVar "rows")) (EVar "failingRowsShown"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more did not pass")))) (EListLit))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n  "))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "the rows that did not pass:"))) (EApp (EApp (EVar "take") (EVar "failingRowsShown")) (EVar "rows"))) (EVar "rest")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the end of the output: ")) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))))))))
(DTypeSig false "outputTail" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "outputTail" ((PVar "text")) (EApp (EApp (EVar "outputTailOf") (EVar "failureOutputTailChars")) (EVar "text")))
(DTypeSig true "testAssertionCount" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" (atom "Env" "MEDAKA_ROOT") (atom "Env" "MEDAKA")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "testAssertionCount" ((PVar "path") (PVar "extraArgs")) (EBlock (DoLet false false (PVar "bin") (EApp (EVar "medakaBin") (ELit LUnit))) (DoLet false false (PVar "args") (EApp (EApp (EVar "assertionCountArgs") (EVar "path")) (EVar "extraArgs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "gradeAssertionCount") (EVar "bin")) (EVar "path")) (EVar "args")) (EApp (EApp (EVar "runVerb") (EVar "bin")) (EVar "args"))))))
(DTypeSig true "testAssertionCounts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyEffect ("Exec" (atom "Env" "MEDAKA_ROOT") (atom "Env" "MEDAKA") (atom "Env" "MEDAKA_TEST_JOBS")) None (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "testAssertionCounts" ((PVar "rows")) (EBlock (DoLet false false (PVar "bin") (EApp (EVar "medakaBin") (ELit LUnit))) (DoLet false false (PVar "argvs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "extraArgs"))) (EApp (EApp (EVar "assertionCountArgs") (EVar "path")) (EVar "extraArgs")))) (EVar "rows"))) (DoLet false false (PVar "spawned") (EApp (EApp (EApp (EVar "runCommandBatch") (EVar "bin")) (EApp (EVar "testJobs") (ELit LUnit))) (EVar "argvs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "zipWith3") (ELam ((PTuple (PVar "path") PWild) (PVar "args") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "gradeAssertionCount") (EVar "bin")) (EVar "path")) (EVar "args")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "bin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EVar "run"))))) (EVar "rows")) (EVar "argvs")) (EVar "spawned")))))
(DTypeSig true "testJobs" (TyFun (TyCon "Unit") (TyEffect ("Exec" (atom "Env" "MEDAKA_TEST_JOBS")) None (TyCon "Int"))))
(DFunDef false "testJobs" ((PLit LUnit)) (EMatch (EBinOp "|>" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_TEST_JOBS"))) (EApp (EVar "flatMap") (EVar "Int.parse"))) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EVar "n")) (arm PWild () (EApp (EVar "onlineProcessors") (ELit LUnit)))))
(DTypeSig false "onlineProcessors" (TyFun (TyCon "Unit") (TyEffect ("Exec") None (TyCon "Int"))))
(DFunDef false "onlineProcessors" ((PLit LUnit)) (EBinOp "|>" (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "cmd") (PVar "args"))) (EApp (EApp (EVar "cpuCountFrom") (EVar "cmd")) (EVar "args")))) (EListLit (ETuple (ELit (LString "nproc")) (EListLit)) (ETuple (ELit (LString "getconf")) (EListLit (ELit (LString "_NPROCESSORS_ONLN")))))) (EApp (EVar "optionOr") (ELit (LInt 4)))))
(DTypeSig false "cpuCountFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "cpuCountFrom" ((PVar "cmd") (PVar "args")) (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EMatch (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "out"))) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "assertionCountArgs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "assertionCountArgs" ((PVar "path") (PVar "extraArgs")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "test"))) (EVar "extraArgs")) (EListLit (EVar "path") (ELit (LString "--json")))))
(DTypeSig false "gradeAssertionCount" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "gradeAssertionCount" ((PVar "bin") (PVar "path") (PVar "args") (PVar "spawned")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "bin") (EVar "args")))) (DoExpr (EMatch (EVar "spawned") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString " — an assertion failed, or the file did not run: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "failureReport") (EVar "out")) (EVar "err")))) (ELit (LString "")))) (EMatch (EApp (EVar "parse") (EVar "out")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": --json output did not parse: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "j")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "summary"))) (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": no \"summary\" in --json output"))))) (arm (PCon "Some" (PVar "summary")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "passed"))) (EVar "summary")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": no \"summary.passed\" in --json output"))))) (arm (PCon "Some" (PVar "p")) () (EMatch (EApp (EVar "asInt") (EVar "p")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": \"summary.passed\" is not an integer"))))) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EVar "n"))))))))))))))))
(DTypeSig true "unrosteredUnits" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unrosteredUnits" ((PVar "namer") (PVar "known") (PVar "entries")) (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EVar "known"))))) (EApp (EApp (EVar "filterMap") (EVar "namer")) (EVar "entries"))))
(DTypeSig true "missingUnits" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "missingUnits" ((PVar "namer") (PVar "wanted") (PVar "entries")) (EBlock (DoLet false false (PVar "present") (EApp (EApp (EVar "filterMap") (EVar "namer")) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EVar "present"))))) (EVar "wanted")))))
(DTypeSig true "unrosteredTestFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "unrosteredTestFiles" ((PVar "dir") (PVar "known")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not list: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "unrosteredUnits") (EVar "testFileStem")) (EVar "known")) (EVar "names"))))))
(DTypeSig true "missingTestFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "missingTestFiles" ((PVar "dir") (PVar "wanted")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not list: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "missingUnits") (EVar "testFileStem")) (EVar "wanted")) (EVar "names"))))))
(DTypeSig false "floorTitleOpen" (TyCon "String"))
(DFunDef false "floorTitleOpen" () (ELit (LString "test \"")))
(DTypeSig false "floorTitleMid" (TyCon "String"))
(DFunDef false "floorTitleMid" () (ELit (LString ".mdk executed ")))
(DTypeSig false "titledFloorName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "titledFloorName" ((PVar "titlePrefix") (PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EVar "floorTitleOpen") (EVar "titlePrefix"))) (EVar "line"))) (ELam ((PVar "rest")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "rest")))) (EApp (EApp (EVar "indexOf") (EVar "floorTitleMid")) (EVar "rest"))))))
(DTypeSig false "gradedFloorName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "gradedFloorName" ((PVar "callOpen") (PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (EVar "callOpen")) (EVar "line"))) (ELam ((PVar "i")) (ELet false (PVar "nameStart") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "callOpen"))) (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "nameStart")) (EVar "j")) (EVar "line")))) (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "nameStart")) (ELit (LString "\""))) (EVar "line")))))))
(DTypeSig false "gradedFloorAfter" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "gradedFloorAfter" (PWild (PList)) (EVar "None"))
(DFunDef false "gradedFloorAfter" ((PVar "callOpen") (PCons (PVar "line") (PVar "rest"))) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "floorTitleOpen")) (EVar "line")) (arm (PCon "Some" PWild) () (EVar "None")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "gradedFloorName") (EVar "callOpen")) (EVar "line")) (arm (PCon "Some" (PVar "graded")) () (EApp (EVar "Some") (EVar "graded"))) (arm (PCon "None") () (EApp (EApp (EVar "gradedFloorAfter") (EVar "callOpen")) (EVar "rest")))))))
(DTypeSig false "floorBlockPairs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "floorBlockPairs" ((PVar "titlePrefix") (PVar "callOpen") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "line") (PVar "rest"))) (EMatch (EApp (EApp (EVar "titledFloorName") (EVar "titlePrefix")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "titled")) () (EMatch (EApp (EApp (EVar "gradedFloorName") (EVar "callOpen")) (EVar "line")) (arm (PCon "Some" (PVar "graded")) () (EBinOp "::" (ETuple (EVar "titled") (EApp (EVar "Some") (EVar "graded"))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "titled") (EApp (EApp (EVar "gradedFloorAfter") (EVar "callOpen")) (EVar "rest"))) (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "floorPairAgrees" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "Bool")))
(DFunDef false "floorPairAgrees" ((PTuple (PVar "titled") (PCon "Some" (PVar "graded")))) (EBinOp "==" (EVar "titled") (EVar "graded")))
(DFunDef false "floorPairAgrees" ((PTuple PWild (PCon "None"))) (EVar "False"))
(DTypeSig true "ungradedRosterRows" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ungradedRosterRows" ((PVar "titlePrefix") (PVar "callOpen") (PVar "roster") (PVar "sourceLines")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EApp (EVar "floorBlockPairs") (EVar "titlePrefix")) (EVar "callOpen")) (EVar "sourceLines"))) (DoLet false false (PVar "graded") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (EVar "floorPairAgrees")) (EVar "pairs")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EVar "graded"))))) (EVar "roster")))))
(DTypeSig false "renderFloorDisagreement" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))
(DFunDef false "renderFloorDisagreement" ((PTuple (PVar "titled") (PCon "None"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "titled"))) (ELit (LString " -> grades nothing"))))
(DFunDef false "renderFloorDisagreement" ((PTuple (PVar "titled") (PCon "Some" (PVar "graded")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "titled"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "graded"))) (ELit (LString ""))))
(DTypeSig true "disagreeingFloorBlocks" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "disagreeingFloorBlocks" ((PVar "titlePrefix") (PVar "callOpen") (PVar "sourceLines")) (EApp (EApp (EVar "map") (EVar "renderFloorDisagreement")) (EApp (EApp (EVar "filter") (ELam ((PVar "pair")) (EApp (EVar "not") (EApp (EVar "floorPairAgrees") (EVar "pair"))))) (EApp (EApp (EApp (EVar "floorBlockPairs") (EVar "titlePrefix")) (EVar "callOpen")) (EVar "sourceLines")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "removeTree" false))))
(DUse false (UseAlias ("env") "Env"))
(DUse false (UseGroup ("io") ((mem "runVerb" false))))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "asArray" false) (mem "asInt" false) (mem "asString" false) (mem "get" false) (mem "parse" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "take" false) (mem "zipWith3" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "drop" false) (mem "endsWith" false) (mem "indexOf" false) (mem "indexOfFrom" false) (mem "join" false) (mem "lines" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false) (mem "unwords" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("test") ((mem "Expectation" true) (mem "expectTrue" false) (mem "pass" false))))
(DTypeSig true "medakaRoot" (TyFun (TyCon "Unit") (TyEffect ((atom "Env" "MEDAKA_ROOT")) None (TyCon "String"))))
(DFunDef false "medakaRoot" ((PLit LUnit)) (EApp (EApp (EVar "Env.getOr") (ELit (LString "MEDAKA_ROOT"))) (ELit (LString "."))))
(DTypeSig true "underRoot" (TyFun (TyCon "String") (TyEffect ((atom "Env" "MEDAKA_ROOT")) None (TyCon "String"))))
(DFunDef false "underRoot" ((PVar "rel")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "medakaRoot") (ELit LUnit)))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ""))))
(DTypeSig true "medakaBin" (TyFun (TyCon "Unit") (TyEffect ((atom "Env" "MEDAKA_ROOT") (atom "Env" "MEDAKA")) None (TyCon "String"))))
(DFunDef false "medakaBin" ((PLit LUnit)) (EApp (EApp (EVar "Env.getOr") (ELit (LString "MEDAKA"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "medakaRoot") (ELit LUnit)))) (ELit (LString "/medaka")))))
(DTypeSig true "spawnTimeoutSeconds" (TyCon "Int"))
(DFunDef false "spawnTimeoutSeconds" () (ELit (LInt 60)))
(DTypeSig true "boundedVerb" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "boundedVerb" ((PVar "cmd") (PVar "args")) (EApp (EApp (EApp (EVar "boundedVerbSeconds") (EVar "spawnTimeoutSeconds")) (EVar "cmd")) (EVar "args")))
(DTypeSig true "boundedVerbSeconds" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "boundedVerbSeconds" ((PVar "secs") (PVar "cmd") (PVar "args")) (EApp (EApp (EVar "runVerb") (ELit (LString "perl"))) (EBinOp "++" (EListLit (ELit (LString "-e")) (EBinOp "++" (EBinOp "++" (ELit (LString "alarm ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "secs")))) (ELit (LString "; exec @ARGV or die qq(exec: $!)"))) (ELit (LString "env")) (EVar "cmd")) (EVar "args"))))
(DTypeSig true "buildWithGc" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "buildWithGc" ((PVar "secs") (PVar "label") (PVar "args")) (EApp (EApp (EApp (EVar "boundedVerbSeconds") (EVar "secs")) (ELit (LString "sh"))) (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "if [ -n \"${GC_PREFIX:-}\" ]; then\n  set -- -I\"$GC_PREFIX/include\" -L\"$GC_PREFIX/lib\" \"$@\"\nelif pkg-config --exists bdw-gc 2>/dev/null; then\n  set -- $(pkg-config --cflags --libs-only-L bdw-gc) \"$@\"\nelif gc_prefix=$(brew --prefix bdw-gc 2>/dev/null) && [ -f \"$gc_prefix/include/gc.h\" ]; then\n  set -- -I\"$gc_prefix/include\" -L\"$gc_prefix/lib\" \"$@\"\nfi\nexec clang \"$@\" -lgc -lm\n")) (EVar "label")) (EVar "args"))))
(DTypeSig true "scratchDir" (TyFun (TyCon "Unit") (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "scratchDir" ((PLit LUnit)) (EApp (EVar "makeTempDir") (ELit (LString "medaka-scratch-"))))
(DTypeSig true "withScratchDir" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Expectation"))) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyCon "Expectation"))))
(DFunDef false "withScratchDir" ((PVar "body")) (EMatch (EApp (EVar "makeTempDir") (ELit (LString "medaka-scratch-"))) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "could not make a scratch directory: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "a directory"))) (ELit (LString "none")))) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "body") (EVar "dir"))) (DoExpr (EMatch (ETuple (EVar "result") (EApp (EVar "removeTree") (EVar "dir"))) (arm (PTuple (PCon "Fail" PWild PWild PWild) PWild) () (EVar "result")) (arm (PTuple (PCon "Pass" PWild PWild) (PCon "Ok" PWild)) () (EVar "pass")) (arm (PTuple (PCon "Pass" PWild PWild) (PCon "Err" (PVar "e"))) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not remove ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "removed"))) (ELit (LString "left behind"))))))))))
(DTypeSig true "makeSymlink" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileWrite" "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "makeSymlink" ((PVar "target") (PVar "at")) (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "at")))
(DTypeSig true "expectSpawnOk" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "cmd"))) None (TyCon "Expectation")))))
(DFunDef false "expectSpawnOk" ((PVar "cmd") (PVar "args")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "cmd") (EVar "args")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "exit 0"))) (ELit (LString "no spawn")))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PVar "a") (EBinOp "++" (EBinOp "++" (ELit (LString "exit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EVar "Pass") (ELit (LString "exit 0"))) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EBinOp "++" (EVar "out") (EVar "err"))))) (ELit (LString "")))) (ELit (LString "exit 0"))) (EVar "a"))))))))))
(DTypeSig true "expectSpawnFails" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Exec" (name "cmd"))) None (TyCon "Expectation"))))))
(DFunDef false "expectSpawnFails" ((PVar "cmd") (PVar "args") (PVar "needle")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "cmd") (EVar "args")))) (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString "nonzero exit, output containing ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "needle")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "want")) (ELit (LString "no spawn")))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PVar "text") (EBinOp "++" (EVar "out") (EVar "err"))) (DoLet false false (PVar "got") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", output "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "text")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited 0, expected it to fail")))) (EVar "want")) (EVar "got")) (EIf (EApp (EApp (EVar "contains") (EVar "needle")) (EVar "text")) (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "got")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString " but its output does not contain "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "needle")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "text")))) (ELit (LString "")))) (EVar "want")) (EVar "got")))))))))))
(DTypeSig true "expectSpawnFailsAll" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "cmd"))) None (TyCon "Expectation"))))))
(DFunDef false "expectSpawnFailsAll" ((PVar "cmd") (PVar "args") (PVar "needles")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "cmd") (EVar "args")))) (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString "nonzero exit, output containing ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "needles")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "want")) (ELit (LString "no spawn")))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PVar "text") (EBinOp "++" (EVar "out") (EVar "err"))) (DoLet false false (PVar "got") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", output "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "text")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited 0, expected it to fail")))) (EVar "want")) (EVar "got")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "text"))))) (EVar "needles")) (arm (PList) () (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "got"))) (arm (PCons (PVar "missing") PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString " but its output does not contain "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "missing")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "text")))) (ELit (LString "")))) (EVar "want")) (EVar "got"))))))))))))
(DTypeSig true "expectSpawnOkLine" (TyFun (TyNamed "cmd" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "Exec" (name "cmd"))) None (TyCon "Expectation"))))))
(DFunDef false "expectSpawnOkLine" ((PVar "cmd") (PVar "args") (PVar "wantLine")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "cmd") (EVar "args")))) (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString "exit 0, output with a line ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "wantLine")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "want")) (ELit (LString "no spawn")))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoLet false false (PVar "text") (EBinOp "++" (EVar "out") (EVar "err"))) (DoLet false false (PVar "got") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "exit ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", output "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "text")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ", expected 0: "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "text")))) (ELit (LString "")))) (EVar "want")) (EVar "got")) (EIf (EApp (EApp (EDictApp "elem") (EVar "wantLine")) (EApp (EVar "lines") (EVar "text"))) (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "got")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited 0 but no output line equals "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "wantLine")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "text")))) (ELit (LString "")))) (EVar "want")) (EVar "got")))))))))))
(DTypeSig true "testFileStem" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "testFileStem" ((PVar "name")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "name")) (EVar "None")))
(DTypeSig true "mdkModuleStem" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "mdkModuleStem" ((PVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "name")))
(DTypeSig true "expectFloor" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")) (TyCon "Expectation")))))
(DFunDef false "expectFloor" ((PVar "label") (PVar "floor") (PVar "counted")) (EBlock (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString ">= ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "floor")))) (ELit (LString " assertions")))) (DoExpr (EMatch (EVar "counted") (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EVar "e")) (EVar "want")) (ELit (LString "spawn/run/parse error")))) (arm (PCon "Ok" (PVar "ran")) () (EBlock (DoLet false false (PVar "got") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " assertions")))) (DoExpr (EIf (EBinOp ">=" (EVar "ran") (EVar "floor")) (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "got")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " — only "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " assertions ran, expected >= "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "floor")))) (ELit (LString " (vacuous-green guard: discovery may have silently stopped finding tests)")))) (EVar "want")) (EVar "got"))))))))))
(DTypeSig false "failureOutputTailChars" (TyCon "Int"))
(DFunDef false "failureOutputTailChars" () (ELit (LInt 2000)))
(DTypeSig false "outputTailOf" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "outputTailOf" ((PVar "limit") (PVar "text")) (EBlock (DoLet false false (PVar "extra") (EBinOp "-" (EApp (EVar "stringLength") (EVar "text")) (EVar "limit"))) (DoExpr (EIf (EBinOp "<=" (EVar "extra") (ELit (LInt 0))) (EVar "text") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "extra")))) (ELit (LString " earlier characters omitted] "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "drop") (EVar "extra")) (EVar "text")))) (ELit (LString "")))))))
(DTypeSig false "failingRowsShown" (TyCon "Int"))
(DFunDef false "failingRowsShown" () (ELit (LInt 5)))
(DTypeSig false "rowTextChars" (TyCon "Int"))
(DFunDef false "rowTextChars" () (ELit (LInt 400)))
(DTypeSig false "failingRows" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failingRows" ((PVar "out")) (EMatch (EApp (EVar "parse") (EVar "out")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "report")) () (EBlock (DoLet false false (PVar "examples") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "rowsAt") (ELit (LString "examples")))) (EApp (EApp (EVar "get") (ELit (LString "doctests"))) (EVar "report")))) (DoLet false false (PVar "rows") (EBinOp "++" (EBinOp "++" (EVar "examples") (EApp (EApp (EVar "rowsAt") (ELit (LString "properties"))) (EVar "report"))) (EApp (EApp (EVar "rowsAt") (ELit (LString "tests"))) (EVar "report")))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "shownText")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "textAt") (ELit (LString "typeError"))) (EVar "report")))) (EApp (EApp (EMethodRef "map") (EVar "shownRow")) (EApp (EApp (EMethodRef "filter") (EVar "rowFailed")) (EVar "rows")))))))))
(DTypeSig false "rowsAt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "rowsAt" ((PVar "field") (PVar "json")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "asArray")) (EApp (EApp (EVar "get") (EVar "field")) (EVar "json"))) (arm (PCon "Some" (PVar "rows")) () (EApp (EMethodRef "toList") (EVar "rows"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "textAt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textAt" ((PVar "field") (PVar "json")) (EApp (EApp (EDictApp "flatMap") (EVar "asString")) (EApp (EApp (EVar "get") (EVar "field")) (EVar "json"))))
(DTypeSig false "rowFailed" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "rowFailed" ((PVar "row")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EApp (EApp (EVar "textAt") (ELit (LString "status"))) (EVar "row"))) (EListLit (EApp (EVar "Some") (ELit (LString "pass"))) (EApp (EVar "Some") (ELit (LString "known-red")))))))
(DTypeSig false "shownRow" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "shownRow" ((PVar "row")) (EBlock (DoLet false false (PVar "place") (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "asInt")) (EApp (EApp (EVar "get") (ELit (LString "line"))) (EVar "row"))) (arm (PCon "Some" (PVar "line")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "name") (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EVar "textAt") (ELit (LString "input"))) (EVar "row"))) (EApp (EApp (EVar "textAt") (ELit (LString "name"))) (EVar "row"))))) (DoLet false false (PVar "compared") (EMatch (ETuple (EApp (EApp (EVar "textAt") (ELit (LString "expected"))) (EVar "row")) (EApp (EApp (EVar "textAt") (ELit (LString "actual"))) (EVar "row"))) (arm (PTuple (PCon "Some" (PVar "want")) (PCon "Some" (PVar "got"))) ((GBool (EBinOp "/=" (ETuple (EVar "want") (EVar "got")) (ETuple (ELit (LString "")) (ELit (LString "")))))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EApp (EVar "shownText") (EVar "want")))) (ELit (LString ", actual "))) (EApp (EVar "$core.display") (EApp (EVar "shownText") (EVar "got")))) (ELit (LString ""))))) (arm PWild () (EListLit)))) (DoLet false false (PVar "detail") (EApp (EApp (EMethodRef "map") (EVar "shownText")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "textAt") (ELit (LString "detail"))) (EVar "row"))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString ": "))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "place") (EVar "name")) (EVar "detail")) (EVar "compared"))))))
(DTypeSig false "shownText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shownText" ((PVar "text")) (EBlock (DoLet false false (PVar "extra") (EBinOp "-" (EApp (EVar "stringLength") (EVar "text")) (EVar "rowTextChars"))) (DoExpr (EIf (EBinOp "<=" (EVar "extra") (ELit (LInt 0))) (EApp (EMethodRef "debug") (EVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "rowTextChars")) (EVar "text"))))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "extra")))) (ELit (LString " later characters omitted]")))))))
(DTypeSig false "failureReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "failureReport" ((PVar "out") (PVar "err")) (EBlock (DoLet false false (PVar "tail") (EApp (EMethodRef "debug") (EApp (EVar "outputTail") (EBinOp "++" (EVar "out") (EVar "err"))))) (DoExpr (EMatch (EApp (EVar "failingRows") (EVar "out")) (arm (PList) () (EVar "tail")) (arm (PVar "rows") () (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EMethodRef "length") (EVar "rows")) (EVar "failingRowsShown"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more did not pass")))) (EListLit))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n  "))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "the rows that did not pass:"))) (EApp (EApp (EVar "take") (EVar "failingRowsShown")) (EVar "rows"))) (EVar "rest")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the end of the output: ")) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))))))))
(DTypeSig false "outputTail" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "outputTail" ((PVar "text")) (EApp (EApp (EVar "outputTailOf") (EVar "failureOutputTailChars")) (EVar "text")))
(DTypeSig true "testAssertionCount" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec" (atom "Env" "MEDAKA_ROOT") (atom "Env" "MEDAKA")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "testAssertionCount" ((PVar "path") (PVar "extraArgs")) (EBlock (DoLet false false (PVar "bin") (EApp (EVar "medakaBin") (ELit LUnit))) (DoLet false false (PVar "args") (EApp (EApp (EVar "assertionCountArgs") (EVar "path")) (EVar "extraArgs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "gradeAssertionCount") (EVar "bin")) (EVar "path")) (EVar "args")) (EApp (EApp (EVar "runVerb") (EVar "bin")) (EVar "args"))))))
(DTypeSig true "testAssertionCounts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyEffect ("Exec" (atom "Env" "MEDAKA_ROOT") (atom "Env" "MEDAKA") (atom "Env" "MEDAKA_TEST_JOBS")) None (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "testAssertionCounts" ((PVar "rows")) (EBlock (DoLet false false (PVar "bin") (EApp (EVar "medakaBin") (ELit LUnit))) (DoLet false false (PVar "argvs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "extraArgs"))) (EApp (EApp (EVar "assertionCountArgs") (EVar "path")) (EVar "extraArgs")))) (EVar "rows"))) (DoLet false false (PVar "spawned") (EApp (EApp (EApp (EVar "runCommandBatch") (EVar "bin")) (EApp (EVar "testJobs") (ELit LUnit))) (EVar "argvs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "zipWith3") (ELam ((PTuple (PVar "path") PWild) (PVar "args") (PVar "run")) (EApp (EApp (EApp (EApp (EVar "gradeAssertionCount") (EVar "bin")) (EVar "path")) (EVar "args")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "bin"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (EVar "run"))))) (EVar "rows")) (EVar "argvs")) (EVar "spawned")))))
(DTypeSig true "testJobs" (TyFun (TyCon "Unit") (TyEffect ("Exec" (atom "Env" "MEDAKA_TEST_JOBS")) None (TyCon "Int"))))
(DFunDef false "testJobs" ((PLit LUnit)) (EMatch (EBinOp "|>" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_TEST_JOBS"))) (EApp (EDictApp "flatMap") (EVar "Int.parse"))) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EVar "n")) (arm PWild () (EApp (EVar "onlineProcessors") (ELit LUnit)))))
(DTypeSig false "onlineProcessors" (TyFun (TyCon "Unit") (TyEffect ("Exec") None (TyCon "Int"))))
(DFunDef false "onlineProcessors" ((PLit LUnit)) (EBinOp "|>" (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "cmd") (PVar "args"))) (EApp (EApp (EVar "cpuCountFrom") (EVar "cmd")) (EVar "args")))) (EListLit (ETuple (ELit (LString "nproc")) (EListLit)) (ETuple (ELit (LString "getconf")) (EListLit (ELit (LString "_NPROCESSORS_ONLN")))))) (EApp (EVar "optionOr") (ELit (LInt 4)))))
(DTypeSig false "cpuCountFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Exec") None (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "cpuCountFrom" ((PVar "cmd") (PVar "args")) (EMatch (EApp (EApp (EVar "runVerb") (EVar "cmd")) (EVar "args")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EMatch (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "out"))) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Some") (EVar "n"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "assertionCountArgs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "assertionCountArgs" ((PVar "path") (PVar "extraArgs")) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "test"))) (EVar "extraArgs")) (EListLit (EVar "path") (ELit (LString "--json")))))
(DTypeSig false "gradeAssertionCount" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DFunDef false "gradeAssertionCount" ((PVar "bin") (PVar "path") (PVar "args") (PVar "spawned")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "unwords") (EBinOp "::" (EVar "bin") (EVar "args")))) (DoExpr (EMatch (EVar "spawned") (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not run `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EIf (EBinOp "/=" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "` exited "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString " — an assertion failed, or the file did not run: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "failureReport") (EVar "out")) (EVar "err")))) (ELit (LString "")))) (EMatch (EApp (EVar "parse") (EVar "out")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": --json output did not parse: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "j")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "summary"))) (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": no \"summary\" in --json output"))))) (arm (PCon "Some" (PVar "summary")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "passed"))) (EVar "summary")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": no \"summary.passed\" in --json output"))))) (arm (PCon "Some" (PVar "p")) () (EMatch (EApp (EVar "asInt") (EVar "p")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": \"summary.passed\" is not an integer"))))) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (EVar "n"))))))))))))))))
(DTypeSig true "unrosteredUnits" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unrosteredUnits" ((PVar "namer") (PVar "known") (PVar "entries")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "known"))))) (EApp (EApp (EMethodRef "filterMap") (EVar "namer")) (EVar "entries"))))
(DTypeSig true "missingUnits" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "missingUnits" ((PVar "namer") (PVar "wanted") (PVar "entries")) (EBlock (DoLet false false (PVar "present") (EApp (EApp (EMethodRef "filterMap") (EVar "namer")) (EVar "entries"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "present"))))) (EVar "wanted")))))
(DTypeSig true "unrosteredTestFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "unrosteredTestFiles" ((PVar "dir") (PVar "known")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not list: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "unrosteredUnits") (EVar "testFileStem")) (EVar "known")) (EVar "names"))))))
(DTypeSig true "missingTestFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "missingTestFiles" ((PVar "dir") (PVar "wanted")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "could not list: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "missingUnits") (EVar "testFileStem")) (EVar "wanted")) (EVar "names"))))))
(DTypeSig false "floorTitleOpen" (TyCon "String"))
(DFunDef false "floorTitleOpen" () (ELit (LString "test \"")))
(DTypeSig false "floorTitleMid" (TyCon "String"))
(DFunDef false "floorTitleMid" () (ELit (LString ".mdk executed ")))
(DTypeSig false "titledFloorName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "titledFloorName" ((PVar "titlePrefix") (PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EVar "floorTitleOpen") (EVar "titlePrefix"))) (EVar "line"))) (ELam ((PVar "rest")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "rest")))) (EApp (EApp (EVar "indexOf") (EVar "floorTitleMid")) (EVar "rest"))))))
(DTypeSig false "gradedFloorName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "gradedFloorName" ((PVar "callOpen") (PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "indexOf") (EVar "callOpen")) (EVar "line"))) (ELam ((PVar "i")) (ELet false (PVar "nameStart") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "callOpen"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "nameStart")) (EVar "j")) (EVar "line")))) (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "nameStart")) (ELit (LString "\""))) (EVar "line")))))))
(DTypeSig false "gradedFloorAfter" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "gradedFloorAfter" (PWild (PList)) (EVar "None"))
(DFunDef false "gradedFloorAfter" ((PVar "callOpen") (PCons (PVar "line") (PVar "rest"))) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "floorTitleOpen")) (EVar "line")) (arm (PCon "Some" PWild) () (EVar "None")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "gradedFloorName") (EVar "callOpen")) (EVar "line")) (arm (PCon "Some" (PVar "graded")) () (EApp (EVar "Some") (EVar "graded"))) (arm (PCon "None") () (EApp (EApp (EVar "gradedFloorAfter") (EVar "callOpen")) (EVar "rest")))))))
(DTypeSig false "floorBlockPairs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "floorBlockPairs" ((PVar "titlePrefix") (PVar "callOpen") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "line") (PVar "rest"))) (EMatch (EApp (EApp (EVar "titledFloorName") (EVar "titlePrefix")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "titled")) () (EMatch (EApp (EApp (EVar "gradedFloorName") (EVar "callOpen")) (EVar "line")) (arm (PCon "Some" (PVar "graded")) () (EBinOp "::" (ETuple (EVar "titled") (EApp (EVar "Some") (EVar "graded"))) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "titled") (EApp (EApp (EVar "gradedFloorAfter") (EVar "callOpen")) (EVar "rest"))) (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "floorPairAgrees" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "Bool")))
(DFunDef false "floorPairAgrees" ((PTuple (PVar "titled") (PCon "Some" (PVar "graded")))) (EBinOp "==" (EVar "titled") (EVar "graded")))
(DFunDef false "floorPairAgrees" ((PTuple PWild (PCon "None"))) (EVar "False"))
(DTypeSig true "ungradedRosterRows" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ungradedRosterRows" ((PVar "titlePrefix") (PVar "callOpen") (PVar "roster") (PVar "sourceLines")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EApp (EVar "floorBlockPairs") (EVar "titlePrefix")) (EVar "callOpen")) (EVar "sourceLines"))) (DoLet false false (PVar "graded") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (EVar "floorPairAgrees")) (EVar "pairs")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "graded"))))) (EVar "roster")))))
(DTypeSig false "renderFloorDisagreement" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))
(DFunDef false "renderFloorDisagreement" ((PTuple (PVar "titled") (PCon "None"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "titled"))) (ELit (LString " -> grades nothing"))))
(DFunDef false "renderFloorDisagreement" ((PTuple (PVar "titled") (PCon "Some" (PVar "graded")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "titled"))) (ELit (LString " -> "))) (EApp (EVar "$core.display") (EVar "graded"))) (ELit (LString ""))))
(DTypeSig true "disagreeingFloorBlocks" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "disagreeingFloorBlocks" ((PVar "titlePrefix") (PVar "callOpen") (PVar "sourceLines")) (EApp (EApp (EMethodRef "map") (EVar "renderFloorDisagreement")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "pair")) (EApp (EVar "not") (EApp (EVar "floorPairAgrees") (EVar "pair"))))) (EApp (EApp (EApp (EVar "floorBlockPairs") (EVar "titlePrefix")) (EVar "callOpen")) (EVar "sourceLines")))))
