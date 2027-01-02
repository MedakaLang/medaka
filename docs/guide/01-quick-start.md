# Quick Start

You can follow along without installing anything in
[the playground](https://medaka-lang.dev), which compiles and runs Medaka in the
browser. Most examples in this guide have a link that opens them there. An example that
needs more than one file, or something a browser page lacks such as command-line
arguments, says so in place of the link. To work on your own machine,
[install Medaka](install.md), put a program in a file ending in `.mdk` and run it:

```
medaka run hello.mdk
```

That command type-checks the source and executes it on the bytecode VM. Use
`medaka build` when you want a native executable you can run again.

## Hello, world

A Medaka program starts at `main`.

```medaka
main = println "Hello world!"
```

Running it prints:

```medaka-expect
Hello world!
```

`main` is a value, not a function. You define it with `main = …` and never with
parameters. When you run the program, `main` is evaluated for its effects, in this
case printing a line. If `main` is a plain value instead, such as `main = 2 + 5`,
running the program prints that value, here `7`.

> ⚠️ **Write `main = …`, not `main () = …`.** A `main` with a parameter is a
> function that nothing ever calls. The compiler warns about it under `medaka check`,
> and `medaka run` and `medaka build` refuse to go ahead:
>
> ```
> error: hello.mdk:1:10: `main` must be a value, not a function; write `main = ...`, not `main () = ...`
> ```

## Doing several things

To do more than one thing, put the statements on separate lines, indented under
`main`. They run top to bottom.

```medaka
main =
  println "What's in the box?"
  println "A fish."
```

```medaka-expect
What's in the box?
A fish.
```

That is all there is to sequencing in Medaka. There is no special keyword for a
block of statements and no wrapper type around IO. Chapter 7 explains how the
compiler still keeps track of which functions do IO.

> ⚠️ **Indentation is the syntax.** Medaka has no braces and no semicolons. The two
> `println` lines above form a block because they are indented under `main` by the
> same amount. When the indentation is wrong, the error is often not about
> indentation. A statement indented one space too far is read as an argument to the
> line above it, and one indented too little has left its block, so a name defined
> there is reported as an `unbound variable`. If an error makes no sense for the line
> it points at, check the columns first. [Layout](../advanced/layout.md) in Advanced
> Topics has the full rule.

## Comments

A line comment starts with `--` and runs to the end of the line. A block comment is
written between `{-` and `-}`, and block comments nest, so you can comment out a
region that already contains one.

```medaka
-- A line comment.
main = println (2 + 5)  -- A comment can also follow code.
```

```medaka-expect
7
```

```medaka
{- A block comment.
   It can span several lines, and {- it nests -} cleanly. -}
main = println (2 + 5)
```

```medaka-expect
7
```

Next: [values, bindings, and types](02-expressions.md), which is what goes on the
right-hand side of those statements.
