# Effects & IO

You have been doing IO since chapter 1: a `println` in `main` prints. This chapter
explains what the compiler was tracking while you did it, and how to read and write
the effect row that appears in a signature.

## IO is a sequence of statements

To do several things in order, write them one per line, indented under the
definition. There is no keyword to open such a block and no wrapper type around the
result.

```medaka
banner : String -> <IO> Unit
banner title =
  println "=="
  println title
  println "=="

main =
  let name = "August"
  banner name
  if name == "August" then println "month closed"
```

```medaka-expect
==
August
==
month closed
```

A block's value is the value of its last statement. `let`, `if`, nested blocks, and
calls to other functions that do IO all work inside one. The only rule is that a
statement whose value is not `Unit` cannot stand on its own; the compiler will not let
a result be thrown away silently.

## The effect row

If IO is not marked by a wrapper type, what stops any function from printing? The
signature does. A function type can carry an effect row, a list of labels in angle
brackets in front of the result type:

```medaka
double : Int -> Int
double n = n * 2

shout : String -> <IO> Unit
shout s = println s

main =
  println (double 21)
  shout "loud"
```

```medaka-expect
42
loud
```

`shout` says `<IO>`, so it may print. `double` has no row, which means it performs no
effects, and the compiler holds it to that. Add a `println` to its body and checking
fails:

```
error: probe.mdk:3:10: performs <Stdout> where only <> is allowed [T-EFFECT-LEAK]
  |
3 |   println "doubling"
  |           ^
  help: `double`'s signature declares no effects; write `<Stdout>` before its result type, or leave the signature off; `Stdout` comes from `println`
```

So a signature tells you whether a function can touch the outside world, and the
answer is checked. You do not have to read the body, and you do not have to trust a
naming convention.

Effect rows are inferred like everything else, so the compiler would have worked out
`<Stdout>` for `shout` on its own. Write the row on top-level definitions anyway, for the
same reason you write the rest of the signature.

## Labels name capabilities

Each label in a row names something in the host environment. The built-in labels
are `Stdout`, `Stderr`, `Stdin`, `Clock`, `Env`, `Exec`, `Rand`, `Net`, `FileRead`,
`FileWrite`, `FileLink`, `Signal`, and `FFI`. A row can name them individually:

```medaka
nap : Int -> <Clock> Unit
nap ms = sleepMs ms

configured : Unit -> <Env> String
configured () = match getEnv "MEDAKA_GUIDE_DEMO"
  Some v => v
  None => "unset"

main =
  nap 1
  println (configured ())
```

```medaka-expect
unset
```

`IO` is the umbrella label. A row of `<IO>` permits any of the labels above except
`FFI`, which has to be named on its own because it leaves the language. Write `<IO>`
when you mean "this touches the world" and the specific labels when you want the
signature to say which part of the world. `<Clock, IO>` is legal and means the same
as `<IO>`, since `IO` already includes `Clock`.

```medaka
tick : String -> <Clock, IO> Unit
tick msg =
  sleepMs 1
  println msg

main =
  tick "first"
  tick "second"
```

```medaka-expect
first
second
```

A function cannot claim a narrower row than the functions it calls. `println` is
declared `<Stdout>` in the prelude, so a function that calls it may be annotated
`<Stdout>` or the wider `<IO>`, but not `<>` or `<Stderr>`. Narrowing what a caller
has to permit would hide an effect, and the compiler refuses it.

You can declare your own labels with `effect`, and rows can contain variables
(`<e>`) and open tails (`<IO | e>`) so that a higher-order function can pass its
argument's effects through. Those are out of scope for this guide. The
[effects topic](../advanced/effects-1-rows.md) in Advanced Topics covers them,
and the [syntax reference](../spec/SYNTAX.md) has the spellings.
If you mean to rely on a row when deciding whether to run someone else's code,
read [What the Check Guarantees](../advanced/effects-8-threat-model.md) first.

## What `do` is not

If you have used a language where IO lives in a `do` block, do not reach for `do`
here. Medaka has `do`, and chapter 8 is about it, but it is for chaining `Option`,
`Result`, and similar values, not for sequencing IO. Putting `println` statements in
a `do` block is an error:

```
error: probe.mdk:3:4: this `do` block needs a `Thenable` value here, such as `Option` or
`Result`, but got `Unit` [T-TYPE-MISMATCH]
  |
3 |     println "step one"
  |     ^
  help: no statement of this block is a `Thenable`, and a plain block runs its statements in order: write one, without the `do`
```

> ⚠️ **`<-` only works inside `do`.** It is the piece of `do` syntax that most often
> leaks into a plain block, because it is what other languages build IO blocks from.
> In a plain block it is an error that names the fix:
>
> ```
> error: probe.mdk:5:7: `<-` is only valid inside a `do` block; outside one, bind the value with `let x = ...`
> ```

## Mutation is not an effect

`Ref` cells, from chapter 2, are the other thing people mean by "side effect", and
Medaka does not track them. Writing to a cell carries no label. A function that
allocates a `Ref`, mutates it, and reads it back is pure as far as the type system
is concerned:

```medaka
sumTo : Int -> Int
sumTo n =
  let total = Ref 0
  let step = i => total := !total + i
  each step [1..=n]
  !total

main = println (sumTo 10)
```

```medaka-expect
55
```

`sumTo` has no row and needs none. A `Ref` created inside a function and never
handed out is invisible from outside: same input, same output. (`each step xs`
calls `step` on every element for its effect and returns `Unit`, which is why it
fits as a statement where `map step xs` would not: that produces a `List Unit`,
and a statement is not allowed to discard a non-`Unit` value silently.) The row tracks the
observable boundary, meaning the console, the filesystem, the clock, and the
network, not every assignment.

> ⚠️ **An empty row does not mean "no mutation".** It means the function cannot
> reach the world. A `Ref` passed in as an argument can still be written to by a
> function with no row, and the caller sees the write. Read the parameter types, not
> only the row.

## Printing while you debug

A `println` in a function whose signature has no row is an error, as shown above. While
you debug, add `<Stdout>` to that signature and to those of the functions that call it,
or take the signatures off and let the compiler infer it. When that is too many
signatures, collect the values in a `Ref`, which needs no row, and print them from
`main`:

```medaka
import list.{reverse}

seen : Ref (List String)
seen = Ref []

note : String -> Unit
note s = seen := s :: !seen

total : List Float -> Float
total xs =
  note (debug xs)
  fold (+) 0.0 xs

main =
  println (total [4.5, 1200.0])
  each println (reverse !seen)
```

```medaka-expect
1204.5
[4.5, 1200.0]
```

Nothing is printed if the program stops before `main` reaches that last line. To look at
a single expression, [`medaka repl`](10-tooling-and-workflow.md#repl) is quicker.

## The expense log, from a file

The ledger has been a literal list so far. Real ledgers live on disk. Reading a file is
an effect with a label of its own, `FileRead`, and the read returns a `Result` because
it can fail.

```medaka
import fs.{readLines}

logPath : String
logPath = "expenses.log"

writeLog : Unit -> <FileWrite> Result String Unit
writeLog () =
  writeFile
    logPath
    "2026-08-01,Cafe Fish,4.50,food\n2026-08-02,Landlord,1200.0,housing\n"

countEntries : String -> <FileRead> Int
countEntries path = match readLines path
  Ok ls => length ls
  Err _ => 0

main = match writeLog ()
  Err e => println "could not write the log: \{e}"
  Ok () =>
    println "wrote \{logPath}"
    println (countEntries logPath)
```

```medaka-expect
wrote expenses.log
2
```

The failure is a value. `readLines` returns `Result IoError (List String)`, so there
is nothing to catch and nothing to forget, only a `match` you cannot skip. Notice
also that the effect and the failure are tracked separately. `<FileRead>` in the row
says the function reads the disk. `Result` in the return type says the read might not
work. Neither implies the other.

> **Coming from Haskell?** `readLines path` is not an action you build and later
> run. It performs the read where it is written, and its type is the value it
> produced. The effect row replaces the `IO` wrapper, so there is no `IO` in a type
> constructor position anywhere.

## Which files

`<FileRead>` lets `countEntries` read any file. A row can also say which one. Take the
signature off `countEntries`, and `medaka check` prints the one it inferred:

```
countEntries : (a : String) -> <FileRead a> Int
```

The argument now has a name, `a`, and the row uses it: the function reads the file it
is given and no other. When a function builds the path itself, the row can hold the part
that is fixed, followed by a `*`:

```medaka
import fs.{readLines}
import io_error.{IoError}

monthLog : String -> <FileRead "logs/*"> Result IoError (List String)
monthLog month = readLines "logs/\{month}.log"

main = match monthLog "../secret"
  Ok ls => println "\{length ls} entries"
  Err e => println "no log: \{e}"
```

```medaka-expect
no log: logs/../secret.log is outside the granted authority ["logs/*"]
```

The compiler checks that the paths in the body start with `logs/`. Replace the string
with `"/etc/passwd"` and the program is refused:

```
error: probe.mdk:5:27: performs <FileRead "/etc/passwd"> where only <FileRead "logs/*"> is allowed [T-EFFECT-LEAK]
  |
5 | monthLog month = readLines "/etc/passwd"
  |                            ^
  help: `monthLog`'s signature declares <FileRead "logs/*">, and a signature names every effect its body performs
```

What `month` holds is only known when the program runs, so the path is checked again
before the file is opened. Here `"../secret"` leads out of `logs/`, so `monthLog`
returns an `Err`.

A row can name network hosts in the same way, as in `<Net "api.example.com">`. It can
name environment variables too, as in `<Env "HOME">`, but only by their whole names.
[Effects IV](../advanced/effects-4-authority.md) has the rules, and
[`medaka manifest`](../advanced/effects-3-labels.md#the-manifest) prints what a program
may touch without running it.

Turning the lines of the log into `Expense` values is a chain of steps that can each fail,
which is the job of `do`. [Chapter 8](08-do-and-thenables.md) picks up there.
