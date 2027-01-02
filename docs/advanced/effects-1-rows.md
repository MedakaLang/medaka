# Effects I: What the Row Says

[Chapter 7 of the guide](../guide/07-effects-and-io.md) introduced the effect row:
the `<IO>` in `shout : String -> <IO> Unit` says `shout` may touch the world, and
a function with no row may not. This chapter is about what the compiler is doing
behind that sentence. It covers when an effect is charged, what the compiler
infers when you write no row at all, what each built-in label stands for, and the
rows of things that are not functions.

The tool for the whole topic is `medaka check`. Besides reporting errors, it prints
the type it inferred for every top-level binding in your file, row included, so
you can see what the compiler concluded rather than guess. When this guide shows
what `check` printed, the text was pasted from the compiler.

## Latent and immediate

Building a function is pure. Calling it is what performs its effects. The row on an
arrow describes the call, not the construction:

```medaka
makeLogger : String -> String -> <Stdout> Unit
makeLogger prefix = msg => putStrLn "\{prefix}: \{msg}"

main =
  let log = makeLogger "app"
  putStrLn "logger built, nothing printed yet"
  log "first"
  log "second"
```

```medaka-expect
logger built, nothing printed yet
app: first
app: second
```

`makeLogger "app"` returns a closure and prints nothing. The `<Stdout>` sits on the
last arrow, the one from `String` to `Unit`, because that is the arrow whose
application prints. An arrow the function only passes through on the way to
another arrow is pure. (`String -> (String -> <Stdout> Unit)` is the same type;
the formatter drops the parentheses.)

So an expression has two kinds of effect. Its *immediate* row is what evaluating
it performs. Its *latent* rows sit on the arrows in its type and are released when
those arrows are applied. `makeLogger "app"` has an empty immediate row and a
latent `<Stdout>`; `log "first"` has an immediate row of `<Stdout>`.

## Inference

You do not have to write rows. The compiler infers them the way it infers types,
and the rule is simple: the row of a call is the join of the row of the function
expression, the rows of the arguments, and the latent row of the arrow being
applied. A definition's row is the join of everything its body does.

```medaka
double : Int -> Int
double n = n * 2

shout : String -> <Stdout> Unit
shout s = println s

greet name = println "hi \{name}"

twice f x = f (f x)

main =
  println (double 21)
  shout "loud"
  greet "you"
  println (twice double 5)
```

```medaka-expect
42
loud
hi you
20
```

`medaka check` prints:

```
double : Int -> Int
shout : String -> <Stdout> Unit
greet : Display a => a -> <Stdout> Unit
twice : (a -> <e> a) -> a -> <e> a
main : <Stdout> Unit
```

`greet` has no signature and was inferred `<Stdout>` because `println` is `<Stdout>`.
`twice` was inferred with a *variable* in its row: `twice` performs whatever its
argument performs, no more. That is effect polymorphism, and
[the next chapter](effects-2-polymorphism.md) is about it. `main` has a row too,
the join of everything it calls.

> **Coming from Koka or Haskell?** There is no effect handler and no `IO` type
> constructor. A row is a static upper bound the compiler checks and then erases;
> nothing about it exists at runtime, and the program computes the same value with
> or without its annotations.

## A signature is a bound

Write a row and the compiler checks the body against it. The body may perform
less than the row says, never more:

```medaka-nocheck: the program is refused, and the diagnostic is what the example is for
double : Int -> Int
double n =
  println "doubling"
  n * 2

main = println (double 21)
```

```
error: rows.mdk:3:10: performs <Stdout> where only <> is allowed [T-EFFECT-LEAK]
  |
3 |   println "doubling"
  |           ^
  help: `double`'s signature declares no effects; write `<Stdout>` before its result type, or leave the signature off; `Stdout` comes from `println`
```

`<>` is the empty row, the spelling of "pure". The message names the row the
signature allows and the row the expression performs. This is the *escape check*,
the name this topic uses for the comparison of a body's inferred row against its
declared bound, and it is the whole reason to write rows on top-level definitions:
a signature is a promise the compiler holds the body to, transitively. If `double`
called a helper that called a helper that printed, the same error would appear,
at the call in `double`'s body that lets the effect in.

The other direction is always fine. A pure function may be declared with a row, a
`<Stdout>` function may be declared `<IO>`, and a function declared `<Clock, IO>`
is the same as one declared `<IO>`. Declaring more than you perform is safe; it
only makes callers permit more than they need.

## The built-in labels

Every label names something in the host environment, and every extern in the
standard library's runtime catalog declares which one it performs. This is the
vocabulary:

| Label | Performed by |
|---|---|
| `Stdout` | `putStr`, `putStrLn`, `flushStdout` |
| `Stderr` | `ePutStr`, `ePutStrLn` |
| `Stdin` | `readLine`, `readLineOpt`, `readAll`, `readExactly` |
| `FileRead` | `readFile`, `readFileBytes`, `fileExists`, `listDir`, `statFile`, `canonicalizePath`, … |
| `FileWrite` | `writeFile`, `appendFile`, `makeDir`, `removeFile`, `rename`, `fsync`, … |
| `FileLink` | `createSymlink`, `renameLink` |
| `Env` | `getEnv`, `environment`, `executablePath`, `currentDir`, and the primitives behind `env.pid`, `env.hostName` and `env.cpuCount` |
| `Exec` | `runCommand` |
| `Net` | `netResolve`, `netTcpConnect`, `netTcpListen`, `netSend`, `netRecv`, … |
| `Clock` | `wallTimeSec`, `monotonicSec`, `sleepMs` |
| `Rand` | `randomInt`, `randomBool`, `randomFloat`, `randomChar`, `setSeed`, `randomState`, `restoreRandomState`, `osEntropyBytes` |
| `Signal` | the primitives behind the `signal` module |
| `FFI` | any `extern` you declare yourself |

`IO` is not on the list because it is not a label: it is shorthand. Writing `<IO>`
is writing the twelve labels above `FFI`, and the compiler reads the row that way,
so a row that performs `<Stdout>` fits `<IO>`, and an `<IO>` function fits a bound
that spells the twelve labels out (a bound that names only eleven refuses it,
naming the missing label). A message prints a row that holds all twelve as `IO`.
Two things the shorthand does not cover: `FFI`, which has to be named explicitly
because it leaves the language, and any label you declare yourself
([chapter 3](effects-3-labels.md)). That is `IO` with no target selected; under
`--target`, or a `[target] profile` in `medaka.toml`, `IO` stands for only the
labels that target grants, so on `wasmgc/node` an `<IO>` function that runs a
command is refused where it calls `runCommand`. A manifest and a policy never
say `IO`: they list labels, and a policy that names `IO` is refused.

Some runtime externs perform no label at all. `args` reads a command line that
was fixed when the process started, and `buildCommit`, `buildDate`,
`buildFingerprint` and `buildTarget` read constants of the binary. Neither is
something a host grants or refuses, so all five are pure.

Narrow labels let a signature say which part of the world a function touches:

```medaka
say : String -> <Stdout> Unit
say s = putStrLn s

warn : String -> <Stderr> Unit
warn s = ePutStrLn s

now : Unit -> <Clock> Float
now () = monotonicSec ()

both : String -> <Stderr, Stdout> Unit
both s =
  say s
  warn s

main =
  say "to stdout"
  both "twice"
  let t = now ()
  if t >= 0.0 then say "clock read"
```

```medaka-expect
to stdout
twice
clock read
```

`check` prints `main : <Clock, Stderr, Stdout> Unit`. The compiler keeps rows
sorted and deduplicated, so `<Stderr, Stdout>` and `<Stdout, Stderr>` are the same
row.

A function cannot claim a row that leaves out what it calls. Declaring
`say : String -> <Stderr> Unit` and defining it as `say s = println s` is refused:

```
error: rows.mdk:2:16: performs <Stdout> where only <Stderr> is allowed [T-EFFECT-LEAK]
  |
2 | say s = println s
  |                 ^
  help: `say`'s signature declares <Stderr>, and a signature names every effect its body performs; `Stdout` comes from `println`
```

The fix is to declare `say` at `<Stdout>`, or to call `ePutStrLn`.

Several of these labels can carry a *parameter* that says which file, which
variable, or which host: `readFile "cfg/app.toml"` performs
`<FileRead "cfg/app.toml">`, not merely `<FileRead>`. That is
[chapter 4](effects-4-authority.md). Until then, read a bare label as "any of it".

## Values are pure

A top-level binding with no parameters is a value, and a value is computed once,
when the program starts, before `main` runs. So the computation must not touch the
world: a value's row is empty, and looking one up costs nothing. Code that has an
effect is a function. Give it a unit parameter and call it from `main`:

```medaka
banner : Unit -> <IO> Unit
banner () = println "== banner =="

greeting : String
greeting = "hello"

count : Unit -> <Stdout> Int
count () =
  putStrLn "counting"
  3

main =
  banner ()
  println greeting
  println (count ())
```

```medaka-expect
== banner ==
hello
counting
3
```

The effect happens at the call, so `count ()` prints `counting` each time it is
called, and a function that calls it performs `<Stdout>` in its own row like any
other function.

> ⚠️ **A row-less signature on a value is a promise of purity.** `greeting : String`
> says the value is computed without reaching the world, and `check` rejects a value
> whose initialiser performs `<Stdout>`, `<IO>` or any other label. The rewrite is
> always the same: `name () = ...`, called from `main`. Mutating a `Ref` has no label,
> so it is allowed in a value's initialiser, but prefer a function when the result
> depends on mutable state.

Function signatures and value signatures now read alike: a missing row means `<>`.

## Statements and discarded values

Inside a block, each line is a statement, and a statement that produces anything
other than `Unit` is an error:

```
error: rows.mdk:11:2: this statement's value (`String`) is discarded; only a `Unit` expression may stand alone as a statement [T-DISCARDED-VALUE]
  |
11 |   "a string statement"
  |   ^
```

This is not an effect rule, but it is the rule that keeps effect rows honest in
imperative code. A function whose result carries information, such as a
`Result` from `writeFile`, has to be matched on or bound with `let _ =`; it cannot
be dropped by accident. The two rules together mean that reading a block top to
bottom tells you both what it does and what it ignores.

## What is not an effect

The row tracks the boundary between the program and its host. Three things people
sometimes expect on it are not there, on purpose.

**Mutation.** Writing to a `Ref` cell has no label. A function that allocates a
cell, updates it, and reads it back is pure as far as the row is concerned, and so
is one that writes to a cell it was handed. Chapter 7 of the guide has the
example; the reasoning is that a cell is memory, not the world.

**Failure.** `panic` stops the program and `exit` ends it; neither has a label.
Recoverable failure is a value, `Result` or `Option`, and the type system tracks
it there.

**Allocation and time spent.** The row says nothing about cost.

What is left is exactly the set of things a host could grant or refuse: the
console, the filesystem, the environment, subprocesses, the network, the clock,
randomness, and foreign code. [Chapter 3](effects-3-labels.md) shows what a host
does with that list.
