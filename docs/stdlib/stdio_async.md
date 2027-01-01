# stdio_async

The program's own standard input and output as a byte channel, for
the async scheduler.

Import it in either form:

```
import stdio_async              -- StdioAsync.readUntil
import stdio_async.{readUntil}  -- readUntil
```

Use it for a program that speaks a byte protocol with whatever started
it, such as a server driven over its standard streams. `open` takes the
two streams, `readUntil` and `writeUntil` move bytes with a `Deadline`
of the `async.deadline` module and a `CancelToken` of the
`async.cancel_token` module, and `release` gives the streams back.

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
`writeUntil`.

This works only in a program built with `medaka build`.

## `Stdio`

```
data Stdio  -- abstract: the constructors are not exported
```

An open channel over the program's standard input and output, from
`open`. A program holds at most one at a time.

[Source of `Stdio`](../../stdlib/stdio_async.mdk#L42)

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

[Source of `StdioError`](../../stdlib/stdio_async.mdk#L54)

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

## `readUntil`

```
readUntil : Stdio -> Int -> Deadline -> CancelToken -> Async <Clock, Stdin | e> (Result StdioError ReadResult)
readUntil stdio limit deadline cancelToken
```

Types: [`Stdio`](#stdio), [`Deadline`](async.deadline.md#deadline), [`CancelToken`](async.cancel_token.md#canceltoken), [`Async`](async.md#async-1), [`Result`](core.md#result), [`StdioError`](#stdioerror), [`ReadResult`](process_async.md#readresult)

Reads one chunk of at most `limit` bytes, parking until some arrive.

The result is whatever one read delivers, not a whole message: call it
again for more. `limit` must be from 1 to 4096. When the token is
cancelled, the deadline has passed and bytes are ready all at once,
cancellation is reported first, then the deadline.

[Source of `readUntil`](../../stdlib/stdio_async.mdk#L123)

## `writeUntil`

```
writeUntil : Stdio -> Bytes -> Deadline -> CancelToken -> Async <Clock, Stdout | e> (Result (StdioError, Int) WriteResult)
writeUntil stdio bytes deadline cancelToken
```

Types: [`Stdio`](#stdio), [`Bytes`](bytes.md#bytes-1), [`Deadline`](async.deadline.md#deadline), [`CancelToken`](async.cancel_token.md#canceltoken), [`Async`](async.md#async-1), [`Result`](core.md#result), [`StdioError`](#stdioerror), [`WriteResult`](process_async.md#writeresult)

Writes all of `bytes`, parking whenever standard output is full.

Every result carries the number of bytes written so far, and so does a
failure, in the second half of its `Err`. To resume after a write that
stopped early, write the rest of `bytes`, from that count on. A write
that has put every byte out answers that it finished, whatever has become
of its deadline and its token by then.

[Source of `writeUntil`](../../stdlib/stdio_async.mdk#L155)

