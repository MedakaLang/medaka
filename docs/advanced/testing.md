# Testing in Depth

[Chapter 10 of the guide](../guide/10-tooling-and-workflow.md) showed one doctest,
one property and one named test, all passing. This chapter is about the rest of
what `medaka test` does: what a failure looks like for each kind of test, how a
property's inputs are generated and shrunk, how to control the generator for your
own types, how to replay a failing run, and where tests go when they need to see
a module's private parts.

## Doctests

A doctest is an example in a comment: a line starting with `>`, followed by the
result it should produce. It can sit in a plain `--` comment, or in a doc comment,
where it is also part of the documentation `medaka doc` generates.

```medaka
{- | A greeting for `name`.

   > greet "Ada"
   "hello, Ada"
   > map greet ["a", "b"]
   ["hello, a", "hello, b"] -}
greet : String -> String
greet name = "hello, \{name}"

-- > greet ""
-- "hello, stranger"

main = println (greet "world")
```

The expected result is written the way `debug` renders it, which is how the value
would be written in source: strings in quotes, lists in brackets, constructors by
name. That is why the first expectation is `"hello, Ada"` with its quotes.

In a `--` comment the line is written `-- > expr`, with one space on each side of the
`>`. In a block comment `> expr` stands on a line of its own, at any indentation. A
line that looks like an example with its result and is written another way, such as
`--  > expr`, `-- >expr`, `--> expr` or `{- | > expr`, does not run: the report names
it as `NOT RUN` and ends with `<file>: 1 not run, which fails the run`. The run exits
1 (`"ok": false` under `--json`), since the result under that line was compared with
nothing. Write it as an example. Prose can read this way too: an arrow at the start
of a comment line, a quoted reply, a shell prompt. Reword such a line, or put an
empty comment line (a bare `--`) under it, which says no result follows. Under
`--filter`, a line the filter selects is named and fails the run as well.

The third example is wrong on purpose. A failed doctest reports both sides:

```
$ medaka test greet.mdk
running doctests in greet.mdk
  ok   greet.mdk:3: greet "Ada"
  ok   greet.mdk:5: map greet ["a", "b"]
  FAIL greet.mdk:10: greet ""
       expected: "hello, stranger"
         actual: "hello, "

greet.mdk: 2/3 passed (1 failed, 0 errors)
```

The process exits with status 1 when anything fails, so the command works as a
check in a script or a CI job. When the file has an error, or its program does not
build, no test starts. The status is 1 then too, and the last line says so instead
of counting: `greet.mdk: not run (type error)`.

Keep the examples in a doc comment to the ones that explain the function. An
example that is there to pin an edge case reads better in a plain comment below
the definition, as `greet ""` is here, where it is still run but is not shown to
readers of the reference.

## Assertions

A `test "name" = …` declaration is one assertion. Its body has the type
`Expectation`, built with the functions in the
[`test`](../stdlib/test.md) module, and an expectation carries what was expected
and what was found, so a failure can say more than "false".

Two combinators let one test make several checks. `expectAll` takes a list of
expectations. `expectEach` takes a list of pairs, a label and an expectation, and
puts the label on the failure:

```medaka
import test.{expectAll, expectEach, expectEqual, expectTrue}

double : Int -> Int
double n = n * 2

test "double is even" = expectAll [
  expectTrue (isEven (double 3)),
  expectTrue (isEven (double 0)),
]

test "doubling table" = expectEach [
  ("zero", expectEqual 0 (double 0)),
  ("three", expectEqual 7 (double 3)),
  ("minus one", expectEqual (-2) (double (-1))),
]

main = println (double 2)
```

```
$ medaka test table.mdk
running doctests in table.mdk
  (no doctests found)
  running table.mdk:6: double is even [native]
  ok   table.mdk:6: double is even [native]
  running table.mdk:11: doubling table [native]
  FAIL table.mdk:11: doubling table [native]
       three: expected 7 but got 6

table.mdk: 1/2 passed (1 failed, 0 errors, 0 known-red)
```

The failing row is named, and the two values are shown. A test stops at its first
failure, so `minus one` was not reported on. When each row should be reported
separately, give each its own `test` declaration.

`expectEqual` takes the expected value first. The other assertions follow the
same pattern, and the reference page lists them: comparisons, `expectOk` and
`expectErr` for results, `expectSome` and `expectNone` for options,
`expectWithin` for floats, and several for text.

## Properties

A `prop` states something that should be true of every input, and the test
runner looks for an input that makes it false. Its parameters are annotated, and
the annotations tell the runner what to generate.

For a type you have defined, there is nothing to set up. The runner builds values
from the type's constructors:

```medaka
data Shape = Circle Int | Rect Int Int deriving (Eq, Debug)

area : Shape -> Int
area (Circle r) = 3 * r * r
area (Rect w h) = w * h

prop "area is never negative" (s : Shape) = area s >= 0

main = println (area (Rect 2 3))
```

```
$ medaka test shapes.mdk
running doctests in shapes.mdk
  (no doctests found)
Testing "area is never negative" [native] ... FAILED (s = Rect (-1) 1)
  Seed: 123456789; Cases: 100
```

The property is false, because nothing stops a `Rect` from having a negative
side, and the runner found that. It also did not report the first failure it
came across. A generated `Int` ranges from -1000 to 1000, so the first failing
rectangle was probably something like `Rect (-386) 714`. Before reporting, the
runner *shrinks* the input: it tries smaller values of the same shape and keeps
any that still fail. `Rect (-1) 1` is as small as a failing rectangle gets, and a
counterexample that small usually shows the bug at a glance.

The built-in types are generated the same way, with no setup: `Int`, `Float`,
`Bool`, `Char`, `String`, `Unit`, lists, arrays, options, results and tuples.

## Controlling the generator

Often the constructors allow values the program never creates. An amount of
money is an `Int` underneath, but it is never negative. A property over such a
type would spend its time on inputs that cannot occur, and report failures that
do not matter.

An `Arbitrary` implementation takes over generation for a type. `arbitrary`
draws one value, using the random-number primitives, and `shrink` lists smaller
values to try when a property fails:

```medaka
data Money = Money Int deriving (Eq, Debug)

impl Arbitrary Money where
  arbitrary () = Money (randomInt 0 100000)
  shrink (Money n) =
    if n == 0 then
      []
    else
      [Money (n / 2), Money (n * 3 / 4), Money (n * 7 / 8), Money (n - 1)]

cents : Money -> Int
cents (Money n) = n

prop "fits in a small wallet" (m : Money) = cents m < 500

main = println (cents (Money 10))
```

```
$ medaka test money.mdk
running doctests in money.mdk
  (no doctests found)
Testing "fits in a small wallet" [native] ... FAILED (m = Money 500)
  Seed: 123456789; Cases: 100
```

Every generated `Money` is between 0 and 100,000, and the reported failure is the
smallest one there is.

The runner shrinks greedily. It asks `shrink` for candidates, moves to the first
one that still fails the property, and repeats from there until no candidate
fails. Two things follow for anyone writing a `shrink`:

- **Put the big steps first.** Halving comes before subtracting one, so the
  search covers most of the distance in a few moves.
- **End with a small step.** The last candidate, `n - 1`, is what lets the search
  finish exactly on the boundary instead of somewhere near it.

The number of moves is limited. A `shrink` that only offered `n - 1` would run
out of moves on the way down from a large value, and the runner would report the
value it had reached, with a note that it may not be the smallest.

`shrink` has a default that offers nothing, so an implementation can leave it out
and report failures as generated.

## Seeds and case counts

A property runs against 100 inputs. `--cases` changes the number:

```
$ medaka test --cases 1000 shapes.mdk
```

The inputs come from a seeded generator, and the `Seed:` line under a failure
says which seed produced them. Unless you pass `--seed`, it is always the same
one, so a property that fails keeps failing on the same input until the code
changes, and a run on your machine matches the run in CI. To explore different
inputs, pass a different seed:

```
$ medaka test --seed 7 --cases 20 money.mdk
running doctests in money.mdk
  (no doctests found)
Testing "fits in a small wallet" [native] ... FAILED (m = Money 500)
  Seed: 7; Cases: 20
```

That seed is separate from the one that feeds a program's own random draws. A
test whose body calls `randomInt` draws from the run seed, which is different on
every run unless `MEDAKA_SEED` is set, and a failing run prints it above its
summary:

```
seed: 22593906167437344 (rerun with MEDAKA_SEED=22593906167437344)
```

[Running a script](../guide/11-writing-scripts.md#running-a-script) in the guide
covers `MEDAKA_SEED`. For a property whose body draws nothing, only `--seed`
matters.

## Test files and private names

Doctests and small tests belong next to the code. A larger suite gets a file of
its own, and Medaka has one convention for it: the tests for `ledger.mdk` go in
`ledger_test.mdk`, in the same directory. That file is the module's *test
sibling*, and it has a privilege no other module has. It can import any top-level
name of `ledger`, exported or not.

```medaka-nocheck: two files of a project, run with medaka test rather than checked as one program
-- file: ledger.mdk
public export data Category = Food | Housing | Books deriving (Eq, Ord, Debug)

export data Expense = Expense String Float Category

export
expense : String -> Float -> Category -> Option Expense
expense payee amount category =
  if valid payee amount then Some (Expense payee amount category) else None

valid : String -> Float -> Bool
valid payee amount = payee /= "" && amount > 0.0

amountOf : Expense -> Float
amountOf (Expense _ amount _) = amount

export
total : List Expense -> Float
total xs = fold (acc e => acc + amountOf e) 0.0 xs

-- file: ledger_test.mdk
import ledger.{Category(..), Expense(..), amountOf, expense, total, valid}
import test.{expectAll, expectEqual, expectFalse, expectNone, expectTrue}

test "an empty payee is not valid" = expectFalse (valid "" 4.5)

test "expense refuses a non-positive amount" =
  expectNone (map amountOf (expense "Cafe Fish" 0.0 Food))

test "valid accepts an ordinary expense" = expectAll [
  expectTrue (valid "Cafe Fish" 4.5),
  expectEqual 4.5 (amountOf (Expense "Cafe Fish" 4.5 Food)),
]

prop "total of one expense is its amount" (n : Int) =
  total [Expense "x" (intToFloat n) Food] == intToFloat n
```

`ledger` exports `Expense` abstractly and keeps `valid` and `amountOf` to itself.
Any other module that imported them would be refused. The sibling imports all
three, including the `Expense` constructor, and so it can test the validation
rule directly and build values that `expense` would reject.

```
$ medaka test ledger_test.mdk
running doctests in ledger_test.mdk
  (no doctests found)
Testing "total of one expense is its amount" [native] ... OK (100 tests passed)

ledger_test.mdk: properties 1/1 passed
  running ledger_test.mdk:4: an empty payee is not valid [native]
  ok   ledger_test.mdk:4: an empty payee is not valid [native]
  running ledger_test.mdk:6: expense refuses a non-positive amount [native]
  ok   ledger_test.mdk:6: expense refuses a non-positive amount [native]
  running ledger_test.mdk:9: valid accepts an ordinary expense [native]
  ok   ledger_test.mdk:9: valid accepts an ordinary expense [native]

ledger_test.mdk: 3/3 passed

ledger_test.mdk: total 4/4 passed
```

A report with more than one section, or with more than one engine, closes with that
`total` line. Its numbers are the `passed`, `failed` and
`knownRed` of the `--json` summary: the line reads `P/T passed`, where T is
`passed` + `failed` + `knownRed`.

Three rules keep the privilege from leaking:

- The match is by name and directory. `ledger_test.mdk` is the sibling of the
  `ledger.mdk` beside it and of no other module.
- A sibling may not re-export a private name it imported.
- Only another `*_test.mdk` file may import a test module, so program code
  cannot reach private names by going through a test file.

The module itself is unchanged by any of this. Nothing was exported for the
tests' sake.

## Running many files

`medaka test` takes a file, a directory, or nothing. A directory runs every
`.mdk` file under it, short of any other project inside this one. With no argument, it finds the project the current
directory belongs to and runs all of it:

```
$ medaka test
medaka test: no target given; testing the project at /home/ada/expenses
running doctests in /home/ada/expenses/greet.mdk
  ok   /home/ada/expenses/greet.mdk:3: greet "Ada"
…
```

The exit status is 0 only when every file passes.

A test that never returns holds up the whole run. `--timeout` gives every test,
doctest and property a limit in seconds. One that is still running at the limit
is stopped and reported as an error, and the run goes on with the next:

```
$ medaka test --timeout 10 poll_test.mdk
running doctests in poll_test.mdk
  (no doctests found)
  ok   poll_test.mdk:6: an empty queue has no job
  FAIL poll_test.mdk:8: a closed queue ends the worker
       timed out: still running after 10 s (--timeout 10)
```

## Tests that need something the machine lacks

A test may need a program or a service that is not on every machine. Fail it with
a message that starts with `not run: `:

```medaka
import fs.{isFile}
import test.{Expectation, expectEqual, fail}

withDatabase : (Unit -> <FileRead> Expectation) -> <FileRead> Expectation
withDatabase body = match isFile "/srv/test.db"
  Ok True => body ()
  _ => fail "not run: there is no /srv/test.db"

test "the schema is the current one" =
  withDatabase (_ => expectEqual (Ok "3") (readFile "/srv/test.db.version"))
```

The report shows such a test as `NOT RUN` and counts it apart from the failures.
The run still exits with status 1, so a CI job that lost its database does not
pass by skipping the tests.

`--filter` narrows a run to the tests whose name contains a string. For a
doctest, the string is matched against the example's expression:

```
$ medaka test --filter largest ledger.mdk
running doctests in ledger.mdk
  ok   ledger.mdk:26: largest []

ledger.mdk: 1/1 passed
```

A filter that matches nothing is an error, not a pass. On a directory, a file
that matches nothing prints its own note and is not a failure; the run fails
when a file failed or could not be run (its runner died, or it did not parse),
or when the filter matched no file at all. On a compiled engine (`native` or
`wasm`) a filtered run typechecks a file of `test` and `prop` declarations whole,
as `medaka check` does, before it selects tests, so a type error fails that file
whatever the filter matched; `--engines eval` alone does not.

## Which engine runs the tests

The `[native]` on each line of the transcripts above is the engine. `medaka test`
compiles the file and runs the tests in the compiled program, so tests run the
code your users will run, with access to files, subprocesses and the clock.

`--engines eval` runs them in the interpreter instead, and `--engines
eval,native` runs them under both and fails if either does. `--engines wasm`
runs them as WebAssembly under Node; it needs a Wasm emitter
(`MEDAKA_WASM_EMITTER`), `wasm-tools` and `node`. The interpreter used for tests
is deliberately closed off from the machine: file and environment primitives are
refused there, and printed output is captured. A test, property or doctest that
reaches a refused primitive is an errored row that names the primitive.

On every engine a `test`, property or doctest that panics is a failed row that
names it, and the later ones still run.
[Engines and Targets](engines-and-targets.md) explains the difference and how to
look up what each engine does with a given primitive.
