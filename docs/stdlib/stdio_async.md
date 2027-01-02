# stdio_async

The program's own standard input and output as a byte channel, for
the async scheduler.

Import it in either form:

```
import stdio_async         -- StdioAsync.read
import stdio_async.{read}  -- read
```

Use it for a program that speaks a byte protocol with whatever started
it, such as a server driven over its standard streams. `open` takes the
two streams, `read` and `write` move bytes, `writeAll` writes a whole
message, and `release` gives the streams back.

No operation here has a time limit of its own. Put `async.timeout` or
`async.until` around one to bound it. A `read` that the task of the
limit runs itself, and that is cut, has consumed nothing, and a `write`
has written nothing. The limit also comes first when it is found
together with the bytes. An operation written directly under one limit
tries once before the limit can cut it, also when the limit was reached
before it began; under two limits, one around the other, there is no
such try once the outer one is reached. A read that has answered has
consumed its bytes, also when an `async.race` or a limit that cuts a
scope then drops the answer.

While the channel is open, the protocol has standard output to itself.
Anything else the program prints, with `println` for example, goes to
standard error instead, which is why `open` lists `Stderr` among its
effects, and the ordinary input functions such as
`readLine` read end of input.

A request to terminate also looks like end of input. While the channel is
open, SIGTERM, SIGINT or SIGHUP does not end the program at once, which is
why `open` lists `Signal`. Every
read from then on reports end of input, whatever input is left, so the
program can stop what it started and return. It then ends as killed by
that signal, not with an exit code. More such signals are ignored for three seconds;
one after that ends it at once, and SIGKILL always does. A signal that was
ignored when the channel was opened stays ignored. A program that is not
reading does not notice the request, not even one that waits in
`write`.

This works only in a program built with `medaka build`.

## `Stdio`

```
data Stdio  -- abstract: the constructors are not exported
```

An open channel over the program's standard input and output, from
`open`. A program holds at most one at a time.

[Source of `Stdio`](../../stdlib/stdio_async.mdk#L50)

## `StdioError`

```
data StdioError
  = StdioUnsupported String
  | StdioBusy
  | StdioClosed
  | StdioInvalid String
  | StdioFailed Int String
```

Why a channel operation failed.

- `StdioUnsupported`: the streams cannot carry a channel. `open` answers
this when the program has already read standard input another way, or
when standard error is the same file as standard input or output.
- `StdioBusy`: a channel is already open.
- `StdioClosed`: the channel has been released.
- `StdioInvalid`: an argument was out of range.
- `StdioFailed`: the host reported an error, carried as its number and
message.

[Source of `StdioError`](../../stdlib/stdio_async.mdk#L62)

## `open`

```
open : Unit -> <Signal, Stderr, Stdin, Stdout> Result StdioError Stdio
```

Types: [`Result`](core.md#result), [`StdioError`](#stdioerror), [`Stdio`](#stdio)

Opens the channel, taking over the program's standard input and
output until `release`.

`Err StdioBusy` when a channel is already open. `Err` with
`StdioUnsupported` when the program has already read standard input
another way, or when standard error is the same file as standard input
or output. Nothing has changed in either case.

Output printed before the call is not part of the protocol, and may
arrive on standard output or on standard error. Call `flushStdout` first
when the other side has to receive it.

[Source of `open`](../../stdlib/stdio_async.mdk#L94)

## `release`

```
release : Stdio -> <Stdin, Stdout> Result StdioError Unit
```

Types: [`Stdio`](#stdio), [`Result`](core.md#result), [`StdioError`](#stdioerror)

Closes the channel and gives the program its standard input and
output back. `open` can then be called again.

On `Err (StdioFailed _ _)` the channel is still open, and `release` can
be called again.

[Source of `release`](../../stdlib/stdio_async.mdk#L111)

## `read`

```
read : Stdio -> Int -> Async <Clock, Stdin | e> (Result StdioError Bytes)
read stdio limit
```

Types: [`Stdio`](#stdio), [`Async`](async.md#async-1), [`Result`](core.md#result), [`StdioError`](#stdioerror), [`Bytes`](bytes.md#bytes-1)

Reads one chunk of at most `limit` bytes, parking until some arrive.

The result is whatever one read delivers, not a whole message: call it
again for more. No bytes at all means end of input. `limit` must be from
1 to 4096. A read that is cut has consumed nothing.

[Source of `read`](../../stdlib/stdio_async.mdk#L122)

## `write`

```
write : Stdio -> Bytes -> Async <Clock, Stdout | e> (Result StdioError Int)
write stdio bytes
```

Types: [`Stdio`](#stdio), [`Bytes`](bytes.md#bytes-1), [`Async`](async.md#async-1), [`Result`](core.md#result), [`StdioError`](#stdioerror)

Writes as much of `bytes` as standard output takes at once, at most
4096 bytes, parking until it takes some.

The result is the number of bytes written, which may be fewer than
given; `writeAll` is the form that writes everything. A write that is
cut has written nothing.

[Source of `write`](../../stdlib/stdio_async.mdk#L142)

## `writeAll`

```
writeAll : Stdio -> Bytes -> Async <Clock, Stdout | e> (Result (StdioError, Int) Unit)
writeAll stdio bytes
```

Types: [`Stdio`](#stdio), [`Bytes`](bytes.md#bytes-1), [`Async`](async.md#async-1), [`Result`](core.md#result), [`StdioError`](#stdioerror)

Writes all of `bytes`, parking whenever standard output is full.

A failed write reports how many bytes had gone out, in the second half
of its `Err`. A write that has put every byte out answers `Ok`, also
when the task was cancelled while the last of them went.

A write that is cut part of the way has put some of the bytes out, and
nothing says how many: the other side holds part of a message. A caller
that has to know writes with `write` in a loop of its own and counts.

[Source of `writeAll`](../../stdlib/stdio_async.mdk#L180)

