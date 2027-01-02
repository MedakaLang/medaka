# test_process

Assertions for a test that runs a program.

This is a support module, written for the library itself and its tests. Programs rarely import it.

Import it in either form:

```
import test_process                  -- TestProcess.expectSpawnOk
import test_process.{expectSpawnOk}  -- expectSpawnOk
```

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
spawn, `FileRead` and `FileWrite` for a scratch directory.

## Locating the tree

### `medakaRoot`

```
medakaRoot : Unit -> <Env "MEDAKA_ROOT"> String
```

The root of the Medaka tree under test: `MEDAKA_ROOT`, or `"."` when
it is unset.

Files are located through this rather than through the working
directory, which a test does not control.

[Source of `medakaRoot`](../../stdlib/test_process.mdk#L53)

### `underRoot`

```
underRoot : String -> <Env "MEDAKA_ROOT"> String
underRoot rel
```

The path `rel`, relative to the tree root, resolved under `medakaRoot`.

[Source of `underRoot`](../../stdlib/test_process.mdk#L58)

### `medakaBin`

```
medakaBin : Unit -> <Env "MEDAKA_ROOT", Env "MEDAKA"> String
```

The Medaka binary to spawn: `MEDAKA`, or the binary named medaka in
`medakaRoot ()` when it is unset.

The default is a path, so an unset `MEDAKA` never resolves to another
build on `PATH`.

[Source of `medakaBin`](../../stdlib/test_process.mdk#L67)

## Spawning

### `spawnTimeoutSeconds`

```
spawnTimeoutSeconds : Int
```

The time limit `boundedVerb` puts on one spawn, in seconds.

With a limit on each spawn, a subject that hangs fails its own row
instead of the whole job.

[Source of `spawnTimeoutSeconds`](../../stdlib/test_process.mdk#L77)

### `boundedVerb`

```
boundedVerb : String -> List String -> <Exec> Result String (Int, String, String)
boundedVerb cmd args
```

Types: [`Result`](core.md#result)

Runs `cmd` with `args` as `io.runVerb` does, killing it after
`spawnTimeoutSeconds`.

A killed spawn is an ordinary nonzero exit, not an `Err`.

```medaka
> boundedVerb "sh" ["-c", "printf hi; exit 3"]
Ok (3, "hi", "")
```

[Source of `boundedVerb`](../../stdlib/test_process.mdk#L88)

### `boundedVerbSeconds`

```
boundedVerbSeconds : Int -> String -> List String -> <Exec> Result String (Int, String, String)
boundedVerbSeconds secs cmd args
```

Types: [`Result`](core.md#result)

`boundedVerb` with the time limit given as `secs`, for a spawn that
needs longer than `spawnTimeoutSeconds`.

`cmd` is looked up on `PATH` through the env command, so a command that
does not exist reports exit 127 with env's message on stderr rather than a
spawn that never ran. The wording of that message varies between
systems.

```medaka
> boundedVerbSeconds 5 "sh" ["-c", "printf hi; exit 3"]
Ok (3, "hi", "")
> map ((c, o, e) => (c, o, e /= "")) (boundedVerbSeconds 5 "medaka-no-such-verb" [])
Ok (127, "", True)
```

[Source of `boundedVerbSeconds`](../../stdlib/test_process.mdk#L106)

### `buildWithGc`

```
buildWithGc : Int -> String -> List String -> <Exec> Result String (Int, String, String)
buildWithGc secs label args
```

Types: [`Result`](core.md#result)

Runs clang on `args`, linking Boehm GC and libm, killing it after `secs`
seconds, with `label` as the script's `$0`.

The GC headers and library are found through the GC_PREFIX environment
variable, then pkg-config, then Homebrew, so a test that builds C against the runtime
does not hard-code where the collector lives. `args` carry the flags and
sources and `-o` as they would to clang itself.

```medaka
> map ((code, _, _) => code) (buildWithGc 60 "doctest" ["--version"])
Ok 0
```

[Source of `buildWithGc`](../../stdlib/test_process.mdk#L132)

### `scratchDir`

```
scratchDir : Unit -> <FileWrite> Result String String
```

Types: [`Result`](core.md#result)

A fresh, empty directory for a test that has to write files.

Each call makes a new directory, so a caller that wants one directory for
several uses binds `scratchDir ()` once and shares the result. Two
concurrent runs of the same test do not collide. The caller owns the
directory and removes it. Prefer `withScratchDir`, which removes it.

```medaka
> map (startsWith "/") (scratchDir ())
Ok True
```

[Source of `scratchDir`](../../stdlib/test_process.mdk#L166)

### `withScratchDir`

```
withScratchDir : (String -> <e> Expectation) -> <FileRead, FileWrite | e> Expectation
withScratchDir body
```

Types: [`Expectation`](test.md#expectation)

Runs `body` with a fresh, empty directory of its own, then removes it.

Each call makes a new directory, so the `test` blocks of one file cannot see
each other's files and none can delete another's workspace. Removal is
graded: a directory that cannot be removed fails a test whose `body` passed
rather than being left behind, and a failing `body` is reported as it failed
and still has its directory removed. Before removal the owner is given read
and write access to the tree and search access to its directories, so a
`body` that leaves a mode-000 directory behind does not by itself fail the
cleanup.

```medaka
> withScratchDir (dir => if startsWith "/" dir then Pass "abs" "abs" else Fail "relative" "abs" dir)
Pass "" ""
> withScratchDir (dir => expectSpawnOk "ls" [dir])
Pass "" ""
> withScratchDir (_ => Fail "boom" "1" "2")
Fail "boom" "1" "2"
```

[Source of `withScratchDir`](../../stdlib/test_process.mdk#L187)

## Staging a tree

### `makeSymlink`

```
makeSymlink : String -> String -> <FileWrite, FileLink> Result String Unit
makeSymlink target at
```

Types: [`Result`](core.md#result)

Makes `at` a symbolic link to `target`.

`target` is stored as written, so a relative `target` is read from the
directory `at` lies in, and it need not exist. `at` must not exist: a path
that exists, whether a file, a directory or a link to either, is an `Err`
(`EEXIST`), and so is an `at` in a directory that is not there. A `target`
or `at` that begins with `-` is a path like any other.

```medaka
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
Pass "" ""
```

[Source of `makeSymlink`](../../stdlib/test_process.mdk#L222)

## Grading a spawn

### `expectSpawnOk`

```
expectSpawnOk : (cmd : String) -> List String -> <Exec cmd> Expectation
expectSpawnOk cmd args
```

Types: [`Expectation`](test.md#expectation)

Passes when running `cmd` with `args` exits 0.

Output is not graded. The failure message carries stdout and stderr
concatenated.

```medaka
> expectSpawnOk "true" []
Pass "exit 0" "exit 0"
> expectSpawnOk "false" []
Fail "`false` exited 1: \"\"" "exit 0" "exit 1"
```

[Source of `expectSpawnOk`](../../stdlib/test_process.mdk#L237)

### `expectSpawnFails`

```
expectSpawnFails : (cmd : String) -> List String -> String -> <Exec cmd> Expectation
expectSpawnFails cmd args needle
```

Types: [`Expectation`](test.md#expectation)

Passes when running `cmd` with `args` exits nonzero and its output
contains `needle`.

Both conditions are required: exit 0 fails whatever was printed, and a
nonzero exit whose output lacks `needle` fails naming what was printed.
`needle` is matched against stdout and stderr concatenated.

```medaka
> expectSpawnFails "sh" ["-c", "exit 3"] ""
Pass "nonzero exit, output containing \"\"" "exit 3, output \"\""
> expectSpawnFails "true" [] "boom"
Fail "`true` exited 0, expected it to fail" "nonzero exit, output containing \"boom\"" "exit 0, output \"\""
```

[Source of `expectSpawnFails`](../../stdlib/test_process.mdk#L264)

### `expectSpawnFailsAll`

```
expectSpawnFailsAll : (cmd : String) -> List String -> List String -> <Exec cmd> Expectation
expectSpawnFailsAll cmd args needles
```

Types: [`Expectation`](test.md#expectation)

Passes when running `cmd` with `args` exits nonzero and its output
contains every string in `needles`.

The strings may occur in any order and on different lines, and are
matched against stdout and stderr concatenated. An empty `needles` list
grades the exit code alone. To require the strings on one line, grade
the captured output with `test.expectLineContainsAll`.

```medaka
> expectSpawnFailsAll "sh" ["-c", "printf alpha-beta; exit 3"] ["alpha", "beta"]
Pass "nonzero exit, output containing [\"alpha\", \"beta\"]" "exit 3, output \"alpha-beta\""
> expectSpawnFailsAll "sh" ["-c", "printf alpha; exit 3"] ["alpha", "beta"]
Fail "`sh -c printf alpha; exit 3` exited 3 but its output does not contain \"beta\": \"alpha\"" "nonzero exit, output containing [\"alpha\", \"beta\"]" "exit 3, output \"alpha\""
> expectSpawnFailsAll "true" [] ["alpha"]
Fail "`true` exited 0, expected it to fail" "nonzero exit, output containing [\"alpha\"]" "exit 0, output \"\""
```

[Source of `expectSpawnFailsAll`](../../stdlib/test_process.mdk#L301)

### `expectSpawnOkLine`

```
expectSpawnOkLine : (cmd : String) -> List String -> String -> <Exec cmd> Expectation
expectSpawnOkLine cmd args wantLine
```

Types: [`Expectation`](test.md#expectation)

Passes when running `cmd` with `args` exits 0 and one whole line of its
output equals `wantLine`.

A line that merely contains `wantLine` does not match. Lines are taken
from stdout and stderr concatenated, with a trailing carriage return
removed.

```medaka
> expectSpawnOkLine "echo" ["hi"] "hi"
Pass "exit 0, output with a line \"hi\"" "exit 0, output \"hi\\n\""
> expectSpawnOkLine "echo" ["said hi"] "hi"
Fail "`echo said hi` exited 0 but no output line equals \"hi\": \"said hi\\n\"" "exit 0, output with a line \"hi\"" "exit 0, output \"said hi\\n\""
```

[Source of `expectSpawnOkLine`](../../stdlib/test_process.mdk#L335)

## Grading a directory of suites

### `testFileStem`

```
testFileStem : String -> Option String
testFileStem name
```

Types: [`Option`](core.md#option)

The stem of a `*_test.mdk` file name, or `None` when `name` is not one.

```medaka
> testFileStem "expr_test.mdk"
Some "expr_test"
> testFileStem "expr.mdk"
None
```

[Source of `testFileStem`](../../stdlib/test_process.mdk#L369)

### `mdkModuleStem`

```
mdkModuleStem : String -> Option String
mdkModuleStem name
```

Types: [`Option`](core.md#option)

The module name of a `.mdk` file name, or `None` when `name` is not one.

Unlike `testFileStem` it accepts every Medaka module, so a `*_test.mdk`
sibling is named by its full stem.

```medaka
> mdkModuleStem "set.mdk"
Some "set"
> mdkModuleStem "set_test.mdk"
Some "set_test"
> mdkModuleStem "set.lextok.golden"
None
```

[Source of `mdkModuleStem`](../../stdlib/test_process.mdk#L385)

### `expectFloor`

```
expectFloor : String -> Int -> Result String Int -> Expectation
expectFloor label floor counted
```

Types: [`Result`](core.md#result), [`Expectation`](test.md#expectation)

Passes when `counted`, the result of `testAssertionCount` for the suite
`label`, is `Ok` of at least `floor`.

A count below `floor` fails naming `label` and both numbers, so a suite
that silently stopped discovering its tests is not read as green. An `Err`
fails with its own text, so a suite that failed to spawn, exited nonzero or
reported unparseable output is never mistaken for a count that merely fell
short.

```medaka
> expectFloor "s/a.mdk" 3 (Ok 5)
Pass ">= 3 assertions" "5 assertions"
> expectFloor "s/a.mdk" 3 (Err "boom")
Fail "boom" ">= 3 assertions" "spawn/run/parse error"
> expectFloor "s/a.mdk" 3 (Ok 2)
Fail "s/a.mdk — only 2 assertions ran, expected >= 3 (vacuous-green guard: discovery may have silently stopped finding tests)" ">= 3 assertions" "2 assertions"
```

[Source of `expectFloor`](../../stdlib/test_process.mdk#L404)

### `testAssertionCount`

```
testAssertionCount : String -> List String -> <Exec, Env "MEDAKA_ROOT", Env "MEDAKA"> Result String Int
testAssertionCount path extraArgs
```

Types: [`Result`](core.md#result)

The number of assertions `medaka test --json` reports as passed for the
suite at `path`, or `Err` naming what went wrong.

`extraArgs` are passed to `medaka test` before the path, so a suite that
needs the compiled engine is spawned with `["--native"]`. A suite that
exits nonzero is an `Err`, never a smaller count. The `Err` for a
failing run names the rows that did not pass, then carries the tail of its
output.

[Source of `testAssertionCount`](../../stdlib/test_process.mdk#L534)

### `testAssertionCounts`

```
testAssertionCounts : List (String, List String) -> <Exec, Env "MEDAKA_ROOT", Env "MEDAKA", Env "MEDAKA_TEST_JOBS"> List (Result String Int)
testAssertionCounts rows
```

Types: [`Result`](core.md#result)

`testAssertionCount` for every `(path, extraArgs)` row, with the suites
run side by side.

Each element is what `testAssertionCount` returns for that row, in the
same order, with the same error text. At most `MEDAKA_TEST_JOBS` suites
run at once when that is a positive integer, otherwise at most the number
of available processors, or 4 when that cannot be read.

```medaka
> testAssertionCounts [("no-such-suite.mdk", [])] == [testAssertionCount "no-such-suite.mdk" []]
True
```

[Source of `testAssertionCounts`](../../stdlib/test_process.mdk#L553)

### `testJobs`

```
testJobs : Unit -> <Exec, Env "MEDAKA_TEST_JOBS"> Int
```

How many `medaka test` runs start at once, in `testAssertionCounts` and
for the per-file children of `medaka test <dir>`, and the batch width of
every fixture sweep in test/compiler_cli_test_support.mdk:
`MEDAKA_TEST_JOBS` when it is a positive integer, otherwise the number of
processors available to the process (nproc, else getconf), or 4 when
that cannot be read.

```medaka
> testJobs () > 0
True
```

[Source of `testJobs`](../../stdlib/test_process.mdk#L576)

### `unrosteredUnits`

```
unrosteredUnits : (String -> Option String) -> List String -> List String -> List String
unrosteredUnits namer known entries
```

Types: [`Option`](core.md#option)

The units `namer` finds among `entries` that are absent from `known`.

`namer` turns a directory entry into the name a roster spells, or `None`
for an entry that is not a unit, which is skipped.

```medaka
> unrosteredUnits testFileStem ["a_test"] ["a_test.mdk", "b_test.mdk", "readme.md"]
["b_test"]
```

[Source of `unrosteredUnits`](../../stdlib/test_process.mdk#L634)

### `missingUnits`

```
missingUnits : (String -> Option String) -> List String -> List String -> List String
missingUnits namer wanted entries
```

Types: [`Option`](core.md#option)

The names in `wanted` for which `namer` finds no entry in `entries`.

The complement of `unrosteredUnits`: it reports a roster row naming a
unit that is no longer present. Both functions take the roster before
the entries.

```medaka
> missingUnits testFileStem ["a_test", "b_test"] ["a_test.mdk"]
["b_test"]
```

[Source of `missingUnits`](../../stdlib/test_process.mdk#L650)

### `unrosteredTestFiles`

```
unrosteredTestFiles : String -> List String -> <FileRead> Result String (List String)
unrosteredTestFiles dir known
```

Types: [`Result`](core.md#result)

The `*_test.mdk` stems in `dir` that are absent from `known`.

`known` is the roster plus any exemptions, so an empty result means every
test file in `dir` is accounted for.

[Source of `unrosteredTestFiles`](../../stdlib/test_process.mdk#L663)

### `missingTestFiles`

```
missingTestFiles : String -> List String -> <FileRead> Result String (List String)
missingTestFiles dir wanted
```

Types: [`Result`](core.md#result)

The stems in `wanted` that name no `*_test.mdk` file in `dir`.

Reports a roster row whose file is no longer present.

[Source of `missingTestFiles`](../../stdlib/test_process.mdk#L674)

## Grading a floor roster against its own `test` blocks

### `ungradedRosterRows`

```
ungradedRosterRows : String -> String -> List String -> List String -> List String
ungradedRosterRows titlePrefix callOpen roster sourceLines
```

The names in `roster` that no `test` block in `sourceLines` both names
in its title and grades in its body.

`titlePrefix` is the path prefix the titles are spelled with, such as
`"stdlib/"`, and `callOpen` is the grading call's opening text up to the
quote of its name argument, such as `"floorExpectation \""`.
`sourceLines` is the roster module's own source, read with
`fs.readLines`. A block whose title and grading call name different
units counts for neither; `disagreeingFloorBlocks` reports those. The
roster comes before the scanned lines, as in `unrosteredUnits`.

```medaka
> ungradedRosterRows "s/" "grade \"" ["a", "b"] ["test \"s/a.mdk executed >= 1 assertions\" = grade \"a\""]
["b"]
```

[Source of `ungradedRosterRows`](../../stdlib/test_process.mdk#L756)

### `disagreeingFloorBlocks`

```
disagreeingFloorBlocks : String -> String -> List String -> List String
disagreeingFloorBlocks titlePrefix callOpen sourceLines
```

The blocks in `sourceLines` whose title and grading call name different
units, each rendered as `<titled> -> <graded>`.

A block that grades nothing renders as `<titled> -> grades nothing`.
`ungradedRosterRows` reports the rows such a block leaves ungraded.

```medaka
> disagreeingFloorBlocks "s/" "grade \"" ["test \"s/a.mdk executed >= 1 assertions\" = grade \"b\""]
["a -> b"]
```

[Source of `disagreeingFloorBlocks`](../../stdlib/test_process.mdk#L781)

