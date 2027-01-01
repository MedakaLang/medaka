# term

Whether input and output are connected to a terminal, how big the terminal
is, and whether to use color.

Import it in either form:

```
import term                 -- Term.colorEnabled
import term.{colorEnabled}  -- colorEnabled
```

A terminal is a text screen with a person in front of it. A program's
standard input, output or error may instead be a file or a pipe to another
program, where the escapes that color text are only noise. `connected`
tells the two apart, `size` gives the terminal's width and height, and
`colorEnabled` gives the usual default for color, which a user can override
with environment variables.

The module `term.style` makes the colored text. `term.style.paint` takes a
`Bool` that turns color off, so a program asks once and passes the answer
on:

```medaka
import term as Term
import term.style.{Color(..), bold, color, paint}

main =
  let on = Term.colorEnabled Term.stderr
  ePutStrLn "\{paint on (bold ++ color Red) "error"}: no such file"
```

Asking about a stream has the effect of using that stream, so a program
that already writes to `stderr` may ask about it. Ask about the stream the
text goes to: `stdout` is often a pipe while `stderr` is a terminal.

## Streams

### `Stream`

```
data Stream (e : Effect)  -- abstract: the constructors are not exported
```

One of the program's three standard streams.

The parameter is the effect of using the stream, which is also the effect
of asking about it. The only values are `stdin`, `stdout` and `stderr`.

[Source of `Stream`](../../stdlib/term.mdk#L34)

### `stdin`

```
stdin : Stream <Stdin>
```

Types: [`Stream`](#stream)

Standard input.

[Source of `stdin`](../../stdlib/term.mdk#L37)

### `stdout`

```
stdout : Stream <Stdout>
```

Types: [`Stream`](#stream)

Standard output.

[Source of `stdout`](../../stdlib/term.mdk#L42)

### `stderr`

```
stderr : Stream <Stderr>
```

Types: [`Stream`](#stream)

Standard error.

[Source of `stderr`](../../stdlib/term.mdk#L47)

## Terminals

### `connected`

```
connected : Stream e -> <e> Bool
```

Types: [`Stream`](#stream)

Whether the stream is connected to a terminal, rather than to a file, a
pipe or nothing.

A program compiled to WebAssembly hands its output to its host and has no
terminal, so there the answer is always `False`.

```medaka
import term

main =
  if Term.connected Term.stdin then println "type a name, then Enter"
  println "hello, \{readLine ()}"
```

[Source of `connected`](../../stdlib/term.mdk#L66)

### `Size`

```
data Size
  = Size { width : Int, height : Int }
```

The visible area of a terminal, in character cells.

Instances: `Eq`, `Debug`

[Source of `Size`](../../stdlib/term.mdk#L71)

### `size`

```
size : Stream e -> <e> Option Size
```

Types: [`Stream`](#stream), [`Option`](core.md#option), [`Size`](#size)

The size of the terminal the stream is connected to.

It is `None` when the stream is not connected to a terminal, and when the
terminal does not know its size. The user can resize a terminal while the
program runs, so each call asks again.

```medaka
import list.{replicate}
import term

main =
  let columns = optionOr 80 (map (s => s.width) (Term.size Term.stdout))
  println (stringConcat (replicate columns "-"))
```

[Source of `size`](../../stdlib/term.mdk#L90)

## Color

### `colorEnabled`

```
colorEnabled : Stream e -> <Env "NO_COLOR", Env "FORCE_COLOR", Env "TERM" | e> Bool
colorEnabled stream
```

Types: [`Stream`](#stream)

Whether to color text written to the stream, by the usual conventions.

The first of these that applies decides:

1. `NO_COLOR` is set to anything but the empty text: no color.
2. `FORCE_COLOR` is set to anything but the empty text, "0" or "false":
color, even when the stream is a file or a pipe.
3. `TERM` is "dumb", for a terminal that cannot show color: no color.
4. Otherwise, color when the stream is `connected` to a terminal.

A program with an option of its own for color uses that in place of this
answer when the option is given.

```medaka
import term
import term.style.{Color(..), color, paint}

main =
  let on = Term.colorEnabled Term.stdout
  println (paint on (color Green) "passed")
```

[Source of `colorEnabled`](../../stdlib/term.mdk#L123)

