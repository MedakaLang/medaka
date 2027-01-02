# Tooling & Workflow

Every `medaka` command is a subcommand of one binary. The loop while writing Medaka
is `check`, `fmt`, `lint`, and `test`, with `repl` for quick experiments. This
chapter is a tour of each.

## `check`

`medaka check file.mdk` type-checks a file without running it. Every example in
this guide goes through it. A type error looks like this:

```
error: file.mdk:1:16: no impl of Num for String [T-NO-IMPL]
  |
1 | main = println (1 + "x")
  |                 ^
  help: `+` adds numbers; join strings with `++`, and put a number in one as `"total: \{n}"`
```

The code in brackets has an entry in [Error messages](../reference/errors.md), with
the usual causes and what to change.

`check` reports every error it finds in the file, not only the first, and exits 1 if
there were any. Warnings, such as a non-exhaustive match, are printed but do not
change the exit code.

A declaration that does not parse does not hide the rest: each one that does not
parse gets its error, and beside them `check` reports the unknown names and the
type errors of the declarations that do parse. It leaves out an error that
repairing the syntax might take away, such as a use of the function that did not
parse, so a few errors may still appear only afterwards.

A file with no error gets the type of each of its own top-level names and a last line
that says it passed. `--quiet` leaves the types out and prints that line alone, and
`--types` prints the prelude's types too.

Given a directory, `check` checks every `.mdk` file under it; with no argument it
checks the project around the current directory (the nearest `medaka.toml` above
it). Each clean file gets its `ok` line, each failing file its errors, and the run
ends with a total:

```
$ medaka check
medaka check: no target given; checking the project at /home/me/proj
-- /home/me/proj/main.mdk: ok (5 declaration(s) checked, 0 errors)
-- checked 4 file(s): all ok
```

## `docs`

`medaka docs` prints the documentation installed with the compiler, so it describes
the version you have and needs no network. Its argument can be any of these:

```
medaka docs list.sortOn          # a library function, with its examples
medaka docs json                 # a library module and what is in it
medaka docs effects-and-io       # a page of this guide
medaka docs P-FOR-WHILE          # a diagnostic code
medaka docs remove duplicates    # words to search for
```

When several things match, `docs` lists them with the argument that selects each.
With no argument it lists the guide pages and the library modules.

## `fmt`

```
$ medaka fmt --check file.mdk
file.mdk:12: not formatted
```

```
$ medaka fmt --write file.mdk
formatted file.mdk
```

`fmt` produces one canonical layout, preserves comments, and is idempotent. With no
flag or with `--check`, it reports which files are not formatted, each with the
first line that would change, and changes nothing. `--stdout` prints the formatted result. `--write` rewrites the file in
place. There are no configuration options. Every example in this guide is in `fmt`'s
layout.

## `lint`

```
$ medaka lint file.mdk
warning: file.mdk:1:0: [rule-missing-signature] top-level 'double' has no type signature. Add a `double : …` declaration
  |
1 | double x = x + x
  | ^
```

`lint` checks your source for missing signatures, dead code, hand-written logic that a
standard library function already does, a `match` on an `Option` that `map` or
`optionOr` would replace, and so on.
`medaka lint --list-rules` prints every rule with a description. Each rule can be turned off with `--disable` or
promoted to an error with `--deny`. `--fix` rewrites what it safely can. Unlike
`check`, `lint` has no type information. Its rules look at the shape of the code and
the names in it.

## `test`

`medaka test` runs three kinds of test. All three can live in the source file,
next to the code they test, and the last two can also go in a test file beside
it ([below](#a-test-file-beside-a-module)):

- **Doctests.** A comment of the form `-- > expr` followed by `-- expected`, above a
  definition. `medaka test` evaluates the expression, renders the result with
  `debug`, and compares. The expression is a single one (`let x = 1 in x + 1`,
  not two statements). It may run over several `-- >` lines when the later ones
  are indented under the first, as the arms of a `match` are in code. It sees
  the names its module sees: an example that needs another import belongs in a
  test file. `medaka check` does not read doctests; `medaka test` does.
- **Properties.** `prop "name" (x : T) … = expr` states something that should hold
  for all inputs. It is checked against 100 generated inputs by default. `--cases`
  changes the count and `--seed` replays a particular run.
- **Named tests.** `test "name" = expr` is one assertion, evaluated once. The
  expression has type `Expectation`, from the `test` module, rather than `Bool`.

One file with all three:

```medaka
import test.{expectEqual}

-- Sum every element of a list.
--
-- > total [1, 2, 3]
-- 6
-- > total []
-- 0
total : List Int -> Int
total xs = fold (+) 0 xs

test "total of an empty list is 0" = expectEqual 0 (total [])

prop "total splits over ++" (xs : List Int) (ys : List Int) =
  total (xs ++ ys) == total xs + total ys

main = println (total [1, 2, 3])
```

```medaka-expect
6
```

Running `medaka test` on it:

```
$ medaka test total.mdk
running doctests in total.mdk
  ok   total.mdk:5: total [1, 2, 3]
  ok   total.mdk:7: total []

total.mdk: 2/2 passed
Testing "total splits over ++" [native] ... OK (100 tests passed)

total.mdk: properties 1/1 passed
  running total.mdk:12: total of an empty list is 0 [native]
  ok   total.mdk:12: total of an empty list is 0 [native]

total.mdk: 1/1 passed

total.mdk: total 4/4 passed
```

Both doctests matched, the property held for its 100 generated pairs, and the named
test passed. Each kind of test closes with its own count, and the last line
counts all four. The `main` at the bottom is there
only so the file also runs with `medaka run`. That command executes `main`
on the bytecode VM. To compare its result with the tree evaluator, run
`medaka run --engine eval total.mdk`.

`test` compiles the file with the native backend, the same one `medaka build`
uses, and runs the doctests, properties and named tests through that binary,
which is what the `[native]` on each line records. `--engines eval` runs them in
the tree evaluator, and `--engines eval,native` runs them under both and
fails if either engine fails. `--engines vm` runs the same doctests, properties
and named tests on the bytecode VM. Each test section gets a fresh process.
`--engines wasm` builds them for WebAssembly and
runs them under Node; it needs a Wasm emitter (`MEDAKA_WASM_EMITTER`),
`wasm-tools` and `node`. The tree evaluator does not bind
file, environment or process primitives and has no tail-call elimination, so a
test that passes natively can fail there.

On the VM a test that starts a subprocess is refused, as `medaka run` refuses a
program that does; with no policy, every other effect a test performs runs, as it
does under `medaka run` with no policy. `--policy <file>` with `--engines vm` holds
the run to a policy file, the one `medaka run --policy` reads, and a policy that
grants `Exec` lets those tests run. The flag is an error with any other engine,
because a natively built test is held to nothing. Once a policy is given it has to
grant everything the tests perform, the scratch files a helper writes and the
environment variables it reads included, and a refusal names what is missing. Writing the report,
marking on standard error where each test starts and drawing the cases of a
property are the runner's own work, so `Stdout`, `Stderr` and `Rand` are granted
besides what the file grants.

`--filter <substring>` narrows a run to the tests whose name, or for a doctest
whose expression, contains the substring.

`--quiet` keeps the report to what needs reading: a passing doctest, property or
named test prints no line, while every failure, summary line, refusal and the exit
code stay as they are. Use it when a script or an agent runs `medaka test` after
every edit and only wants to hear about what broke. It does not combine with
`--json`, which prints no per-test lines either.

The target can be a file or a directory. A directory runs every `.mdk` file
under it and fails if any of them fails. A directory of the project that has a
`medaka.toml` of its own is another project: it is left out, and named so that you
can test it by its own path. With no target, `medaka test` tests
the project containing the current directory: it finds the nearest
`medaka.toml` at or above it, prints that root, and tests it as a directory.
Run from a subdirectory, it still covers the whole project. Outside any
project it exits with an error and asks for a target. `--json` needs a single
file target.

A file is typechecked before any of its tests run, so a type error in a test is
reported as `check` reports it, once and at its line, and no test of that file
runs, whichever engine was asked for.

The body of a property is a `Bool`, where a named test's is an `Expectation`.
To state a property with the assertions of the `test` module, wrap the
assertion in `holds`, which is `True` for a pass and `False` for a failure:

```medaka
import test.{expectEqual, holds}

prop "lengths add over ++" (xs : List Int) (ys : List Int) =
  holds (expectEqual (length xs + length ys) (length (xs ++ ys)))

main = println (holds (expectEqual 3 (length [1, 2, 3])))
```

```medaka-expect
True
```

A failing property reports the generated inputs, not the assertion's message.

### Generated inputs

A property's parameters can have any type the runner knows how to build: `Int`,
`Bool`, `Float`, `Char`, `String`, `Unit`, lists, arrays, `Option`, `Result`,
tuples, and any data type of yours made of those. A data type needs no
generator written for it:

```medaka
data Shape = Dot | Box Int Int deriving (Eq, Debug)

area : Shape -> Int
area Dot = 0
area (Box w h) = side w * side h

side : Int -> Int
side n = if n < 0 then 0 - n else n

prop "area is never negative" (s : Shape) = area s >= 0

main = println (area (Box 2 3))
```

```medaka-expect
6
```

Each of the hundred `Shape`s is a `Dot` or a `Box` of two generated numbers.
When a property fails, the runner makes the failing input smaller before it
reports it. With `area (Box w h) = w * h` in place of the line above, the run
ends:

```
Testing "area is never negative" [native] ... FAILED (s = Box (-1) 1)
  Seed: 123456789; Cases: 100
```

A type whose values must obey a rule the constructors do not enforce, such as a
day of the month, takes an `impl Arbitrary` in the module that declares it, and
a property over that type then draws from the impl:

```medaka
data Day = Day Int deriving (Eq, Debug)

impl Arbitrary Day where
  arbitrary () = Day (randomInt 1 31)

next : Day -> Day
next (Day 31) = Day 1
next (Day d) = Day (d + 1)

number : Day -> Int
number (Day d) = d

prop "the next day is a day of the month" (d : Day) =
  number (next d) >= 1 && number (next d) <= 31

main = println (number (next (Day 31)))
```

```medaka-expect
1
```

### A test file beside a module

Tests that would crowd a module go in a file of their own. `shape_test.mdk`
beside `shape.mdk` is the test file of the module `shape`: its imports may name
what `shape` does not export, so a private helper is tested without being
exported. No other module can import from a `_test` file, and no other module
gets to see `shape`'s private names.

```medaka-nocheck: a test file for a module shape that exports Shape and area and keeps side private
import shape.{Shape(..), area, side}
import test.{expectEqual}

test "side drops the sign" = expectEqual 3 (side (0 - 3))

prop "a box is as large as its sides" (w : Int) (h : Int) =
  area (Box w h) == side w * side h
```

`medaka test shape_test.mdk` runs that file, and `medaka test` on the directory
runs it and `shape.mdk` both. A module's doctests are part of the module:
`medaka test shape.mdk` runs them, and running the test file alone does not.
Given a directory, `medaka test` takes every `.mdk` file of the project under it,
subdirectories included: it runs each test file and the doctests of each module. A script in the
directory is checked for doctests like any other file, and its `main` is not run.

## `repl`

```
$ medaka repl
medaka repl (:quit to exit, :reset to clear session)
> 1 + 1
2 : Int
> double x = x * 2
val double : Num a => a -> a
> double 21
42 : Int
> :type double
Num a => a -> a
> 10 / 0
<repl>: runtime error [E-DIV-ZERO]: division by zero
> double 4
8 : Int
> import list.{reverse}
> reverse [1, 2, 3]
[3, 2, 1] : List Int
> :quit
```

Each line is checked, compiled and run on the same bytecode VM as `medaka run`, against
the standard library linked into the `medaka` binary, and its value is printed with its
type. A value prints the way `debug` shows it, so a `String` carries its quotes, and a
`Unit` result prints no line. `:type` prints the general type of an expression, and
`:browse` lists what the session has defined. `:reset` forgets everything defined so far
and `:quit` exits. Nothing persists between sessions.

A runtime error is the error of the line that caused it. The session reports it and goes
on, with everything defined before that line still in place, as `double 4` shows above.

Ctrl-C stops a line that is still running. The session reports `interrupted` and prompts
again, with everything defined before that line still in place. A line that is waiting
inside the runtime (a read, a sleep) is not stopped while it waits: it stops once it is
running Medaka code again, or finishes if little was left to run. Pressing Ctrl-C a second
time before then ends `medaka repl`, as it does at the prompt.
Types, interfaces and `impl`s declared on one line serve the lines after it, and an
`impl` may be entered on a line of its own.

`import` works at the prompt, for the standard library and for the modules of the
project the prompt was started in. A project module is compiled from its source as a
line of its own:

```
$ medaka repl
medaka repl (:quit to exit, :reset to clear session)
> import shapes.{Shape(..), area}
> area (Square 4)
16 : Int
> Circle 2
Circle 2 : Shape
```

A module file is read when it is imported. To pick up an edit made after that, enter
`:reset` and import the module again.

`medaka repl --engine eval` runs the older tree evaluator in place of the VM. It
re-checks every earlier declaration on each line, and binds
the stricter set of primitives that [Engines and Targets](../advanced/engines-and-targets.md)
describes for `medaka test --engines eval`. Reach for it only to compare the two
engines. The REPL is for finding out what an expression does, not for building
anything.

## The playground

The [playground](https://medaka-lang.dev) is the same compiler, compiled to
WebAssembly and running in your browser with no server. It offers one action: edit,
run, read the output. The browser executes the WebAssembly build. There is no `fmt`, `lint`,
`test`, or project layout there, because there is no filesystem. Use it to try
something in a few seconds, and switch to the command line once you are keeping the
code.

## `build`

`medaka build file.mdk -o prog` compiles a program to a native executable through
LLVM. The garbage collector and the library code the program uses are inside the
executable. On Linux it loads only the system's C and math libraries, and a program that
prints one line is about 220 KB. Build on a system whose glibc is no newer than the one on
the machine that will run it.

A second backend produces WebAssembly, and is what the playground runs on.
[Engines and Targets](../advanced/engines-and-targets.md) in Advanced Topics covers
how the ways of running a program differ, and
[Testing in Depth](../advanced/testing.md) picks up where the `test` section above
leaves off.

---

Chapters 1 through 8 covered the language, chapter 9 how to arrange
it in files, and this one the tools. [Writing a script in Medaka](11-writing-scripts.md)
puts them to work on one-off jobs. From here, the [syntax reference](../spec/SYNTAX.md)
is the precise account of what the compiler accepts, and the
[stdlib reference](../stdlib/index.md) lists what ships beyond the prelude.
