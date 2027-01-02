# io

Printing to standard error, printing values for debugging, and running a
command.

Import it in either form:

```
import io             -- Io.eprintln
import io.{eprintln}  -- eprintln
```

`eprintln` writes a line to standard error, `inspect` prints a value as
Medaka source, and `runCommandOk` runs a program and gives back what it
wrote. Ordinary output and input need no import: `print`, `println`,
`readLine`, `readAll` and `exit` are in scope in every file.

Files are in `fs`, the program's arguments and environment variables in
`env`, and programs that run with a time limit or alongside this one in
`process`. `ownerOnlyMode` and `isPrivateMode` are also exported here from
`file_mode`.

## Standard error

### `eprint`

```
eprint : Display a => a -> <Stderr> Unit
eprint x
```

Types: [`Display`](core.md#display)

Writes a value to standard error with no trailing newline.

The value is rendered with `display`, like `print`.

[Source of `eprint`](../../stdlib/io.mdk#L28)

### `eprintln`

```
eprintln : Display a => a -> <Stderr> Unit
eprintln x
```

Types: [`Display`](core.md#display)

Writes a value to standard error, followed by a newline.

The value is rendered with `display`, like `println`. Use it for
diagnostics and errors so they do not mix with standard output.

```medaka
import io.{eprintln}

main = match args ()
  [] =>
    eprintln "usage: count <file>..."
    exit 2
  files => println (length files)
```

[Source of `eprintln`](../../stdlib/io.mdk#L49)

## Debug output

### `inspect`

```
inspect : Debug a => a -> <Stdout> Unit
inspect x
```

Types: [`Debug`](core.md#debug)

Writes a value to standard output in its `debug` rendering, followed by
a newline.

Unlike `println`, strings and characters are quoted and constructors are
shown by name, so the output reads as Medaka source. Use it to trace
values without writing a `Display` instance.

```medaka
import io.{inspect}

main =
  println "1"
  inspect "1"
  inspect (Some "a b")
```

This prints `1`, then `"1"`, then `Some "a b"`.

[Source of `inspect`](../../stdlib/io.mdk#L73)

## Commands

### `runCommandOk`

```
runCommandOk : (cmd : String) -> List String -> <Exec cmd> Result String (String, String)
runCommandOk cmd args
```

Types: [`Result`](core.md#result)

Runs a program with arguments and waits for it, folding a spawn
failure and a nonzero exit into one `Err`.

`Ok` carries the captured stdout and stderr on a zero exit. `Err` names
the command and carries the host's message on a spawn failure, or the
exit code and captured stderr on a nonzero exit.

```medaka
> runCommandOk "true" []
Ok ("", "")
```

[Source of `runCommandOk`](../../stdlib/io.mdk#L88)

### `runVerb`

```
runVerb : (cmd : String) -> List String -> <Exec cmd> Result String (Int, String, String)
runVerb cmd args
```

Types: [`Result`](core.md#result)

Runs a program with arguments and waits for it, returning the exit
code, stdout, and stderr.

Only a failure to start the program is `Err`, with the host's message. A
nonzero exit is still `Ok`, so a caller can assert on the exit code and
stderr of a failing run. `runCommandOk` folds a nonzero exit into `Err`
instead.

```medaka
> runVerb "true" []
Ok (0, "", "")
> runVerb "sh" ["-c", "printf err >&2; exit 3"]
Ok (3, "", "err")
```

[Source of `runVerb`](../../stdlib/io.mdk#L124)

## File permissions

### `ownerOnlyMode`

```
ownerOnlyMode : Int
```

See [file modes and private writes](file_mode.md).

[Source of `ownerOnlyMode`](../../stdlib/io.mdk#L19)

### `isPrivateMode`

```
isPrivateMode : Int -> Bool
```

See [file modes and private writes](file_mode.md).

[Source of `isPrivateMode`](../../stdlib/io.mdk#L19)

