# process_async

Child processes under the async scheduler: reads, writes, waits and
launches that park the task until they finish, a deadline passes, or
they are cancelled.

Import it in either form:

```
import process_async               -- ProcessAsync.startUntil
import process_async.{startUntil}  -- startUntil
```

Each operation takes a `Deadline` of the `async.deadline` module and a
`CancelToken` of the `async.cancel_token` module. It parks the task
instead of blocking, so other tasks run meanwhile, and it returns as soon
as the work is done, the deadline passes, or the token is cancelled. When
more than one of those is true at once, cancellation is reported first,
then the deadline.

`startUntil` launches a program, `readUntil` and `writeUntil` move bytes
through its pipes, `drainUntil` reads a pipe to its end, `waitUntil`
waits for it to exit, and `terminateUntil` stops it. The `process` module holds the types they share and the forms
that do not wait. Like `process`, this works in a program built with
`medaka build` and under `medaka run --policy <file>`.

A child's output is read while it runs: each stream is drained in a task
of its own, so a child that fills one pipe while the other is being read
cannot stall, and the child is waited for meanwhile.

```medaka
import async.{run, await, liftIO}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
import async.scope.{Scope, scope}
import process.{
  spawnOptions, PipeChoice(..), GroupChoice(..), OutputStream(..), ProcessError,
  dispose
}
import process_async.{
  startUntil, drainUntil, waitUntil, StartResult(..), DrainResult, WaitResult
}
import time.duration.{seconds}

capture : String ->
  <Clock, Exec "/bin/sh"> Option (Result ProcessError WaitResult, Result ProcessError DrainResult, Result ProcessError DrainResult)
capture script = run (defer
  deadline <- Deadline.after (seconds 10)
  token <- CancelToken.new ()
  let opts = {
    spawnOptions |
    arguments = ["-c", script],
    stdin = Null,
    stdout = Piped,
    stderr = Piped,
    group = OwnGroup,
  }
  started <- startUntil "/bin/sh" opts deadline token
  match started
    Ok (Started p) => scope (owner => defer
      out <- Scope.spawnTask owner (drainUntil p ChildStdout None deadline token)
      err <- Scope.spawnTask owner (drainUntil p ChildStderr None deadline token)
      ended <- waitUntil p deadline token
      o <- await out
      e <- await err
      _ <- liftIO (u => dispose p)
      deferPure (Some (ended, o, e)))
    _ => deferPure None)

main = println (debug (capture "echo out; echo err >&2; exit 3"))
```

A wait that answers `WaitTimedOut` or `WaitCancelled` leaves the child
running; stop it with `terminateUntil` before `process.dispose`.

## Results

### `ReadResult`

```
data ReadResult
  = Read Bytes
  | EndOfStream
  | ReadTimedOut
  | ReadCancelled
```

Types: [`Bytes`](bytes.md#bytes-1)

How a read ended: `Read` with the bytes that arrived, `EndOfStream`
when the other side closed the stream, or the reason it stopped early.

Instances: `Eq`, `Debug`

[Source of `ReadResult`](../../stdlib/process_async.mdk#L88)

### `DrainResult`

```
data DrainResult
  = Drained Bytes
  | DrainLimited Bytes
  | DrainTimedOut Bytes
  | DrainCancelled Bytes
```

Types: [`Bytes`](bytes.md#bytes-1)

How `drainUntil` ended, with the bytes it read: `Drained` when the
stream ended, `DrainLimited` when the child wrote more than the limit, or
the reason it stopped early.

Instances: `Eq`, `Debug`

[Source of `DrainResult`](../../stdlib/process_async.mdk#L98)

### `WriteResult`

```
data WriteResult
  = Written Int
  | WriteTimedOut Int
  | WriteCancelled Int
```

How a write ended. Every case carries the number of bytes written
before it ended, which for `Written` is all of them.

Instances: `Eq`, `Debug`

[Source of `WriteResult`](../../stdlib/process_async.mdk#L107)

### `WaitResult`

```
data WaitResult
  = ChildExited ExitStatus
  | WaitTimedOut
  | WaitCancelled
```

Types: [`ExitStatus`](process.md#exitstatus)

How a wait ended: `ChildExited` with the child's exit status, or the
reason the wait stopped early.

Instances: `Eq`, `Debug`

[Source of `WaitResult`](../../stdlib/process_async.mdk#L115)

## Reading and writing

### `readUntil`

```
readUntil : Process p -> OutputStream -> Int -> Deadline -> CancelToken -> Async <Clock, Exec p | e> (Result ProcessError ReadResult)
readUntil p stream limit deadline token
```

Types: [`Process`](core.md#process), [`OutputStream`](process.md#outputstream), [`Deadline`](async.deadline.md#deadline), [`CancelToken`](async.cancel_token.md#canceltoken), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror), [`ReadResult`](#readresult)

Reads one chunk of at most `limit` bytes from `stream`, parking until
some arrive.

The result is whatever one read delivers, not a whole message: call it
again for more. A read that stops early has consumed nothing.

[Source of `readUntil`](../../stdlib/process_async.mdk#L165)

### `writeUntil`

```
writeUntil : Process p -> Bytes -> Deadline -> CancelToken -> Async <Clock, Exec p | e> (Result (ProcessError, Int) WriteResult)
writeUntil p bytes deadline token
```

Types: [`Process`](core.md#process), [`Bytes`](bytes.md#bytes-1), [`Deadline`](async.deadline.md#deadline), [`CancelToken`](async.cancel_token.md#canceltoken), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror), [`WriteResult`](#writeresult)

Writes all of `bytes` to the child's standard input, parking whenever
the pipe is full.

A write that stops early reports how many bytes it had written, and so
does a failed one, in the second half of its `Err`. To resume, write the
rest of `bytes`, from that count on. A write that has put every byte out
answers `Written`, whatever has become of its deadline and its token by
then.

[Source of `writeUntil`](../../stdlib/process_async.mdk#L208)

### `drainUntil`

```
drainUntil : Process p -> OutputStream -> Option Int -> Deadline -> CancelToken -> Async <Clock, Exec p | e> (Result ProcessError DrainResult)
drainUntil p stream limit deadline token
```

Types: [`Process`](core.md#process), [`OutputStream`](process.md#outputstream), [`Option`](core.md#option), [`Deadline`](async.deadline.md#deadline), [`CancelToken`](async.cancel_token.md#canceltoken), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror), [`DrainResult`](#drainresult)

Reads `stream` to its end and answers everything it held.

`limit` is the most bytes kept: when the child writes more, reading
stops and the answer is `DrainLimited` with the first `limit` bytes,
with the rest left in the pipe. A limit of zero or less stops at the
first byte, and `None` keeps everything. A drain that stops early
answers the bytes read before it stopped.

To run a child and collect its output, start it with standard output
and standard error piped, drain each stream in a task of its own
(`async.scope.spawnTask`), and `waitUntil` it: a child that fills a pipe
nobody reads waits for ever.

[Source of `drainUntil`](../../stdlib/process_async.mdk#L279)

## Waiting and stopping

### `waitUntil`

```
waitUntil : Process p -> Deadline -> CancelToken -> Async <Clock, Exec p | e> (Result ProcessError WaitResult)
waitUntil p deadline token
```

Types: [`Process`](core.md#process), [`Deadline`](async.deadline.md#deadline), [`CancelToken`](async.cancel_token.md#canceltoken), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror), [`WaitResult`](#waitresult)

Waits for the child to exit.

Only the child itself is waited for. Processes it started may outlive
it.

[Source of `waitUntil`](../../stdlib/process_async.mdk#L318)

## Launching

### `LaunchStop`

```
data LaunchStop ticket
  = LaunchStopped
  | LaunchCleanupPending ticket (Option ProcessError)
  | LaunchCleanupFailed ProcessError
```

Types: [`Option`](core.md#option), [`ProcessError`](process.md#processerror)

What became of a launch that was stopped before it finished.

`LaunchStopped` means nothing is left to clean up. `LaunchCleanupPending`
hands back the ticket of a child that may still exist, with the error
that interrupted the cleanup when there was one. Keep the ticket and
pass it to `process.abortStart` until that reports the launch settled.
`LaunchCleanupFailed` is final, and carries the error the launch ended
with.

[Source of `LaunchStop`](../../stdlib/process_async.mdk#L368)

### `StartResult`

```
data StartResult process ticket
  = Started process
  | StartTimedOut (LaunchStop ticket)
  | StartCancelled (LaunchStop ticket)
```

Types: [`LaunchStop`](#launchstop)

How `startUntil` ended: `Started` with the running process, or the
reason it stopped early together with what became of the launch.

[Source of `StartResult`](../../stdlib/process_async.mdk#L375)

### `startUntil`

```
startUntil : (program : String) -> SpawnOptions -> Deadline -> CancelToken -> Async <Clock, Exec program | e> (Result (StartError (LaunchTicket program)) (StartResult (Process program) (LaunchTicket program)))
startUntil program opts deadline token
```

Types: [`SpawnOptions`](process.md#spawnoptions), [`Deadline`](async.deadline.md#deadline), [`CancelToken`](async.cancel_token.md#canceltoken), [`Async`](async.md#async-1), [`Result`](core.md#result), [`StartError`](process.md#starterror), [`LaunchTicket`](core.md#launchticket), [`StartResult`](#startresult), [`Process`](core.md#process)

Starts `program`, parking until the child is running.

The parking form of `process.start`. When the deadline passes or the
token is cancelled first, the launch is aborted, and the result says
whether that finished. An `Err` is a launch that failed on its own, as
`process.start` reports it.

A task cancelled while it waits here, by an `async.timeout` or
`async.until` around it, aborts the launch before it ends, so the child
does not run on without an owner.

Any number of tasks may be starting a program at one time. The runtime
queues a few launches at once, and a call that finds the queue full
parks until there is room.

[Source of `startUntil`](../../stdlib/process_async.mdk#L394)

### `StopResult`

```
data StopResult
  = Stopped ExitStatus
  | Killed ExitStatus
  | KillTimedOut
```

Types: [`ExitStatus`](process.md#exitstatus)

How `terminateUntil` ended.

`Stopped` means the child exited after being asked to. `Killed` means it
had to be killed. Both carry its exit status. `KillTimedOut` means it was
still running when the deadline passed, so the caller still owns the
process.

Instances: `Eq`, `Debug`

[Source of `StopResult`](../../stdlib/process_async.mdk#L482)

### `terminateUntil`

```
terminateUntil : Process p -> Duration -> Deadline -> Async <Clock, Exec p | e> (Result ProcessError StopResult)
terminateUntil p grace deadline
```

Types: [`Process`](core.md#process), [`Duration`](time.duration.md#duration), [`Deadline`](async.deadline.md#deadline), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror), [`StopResult`](#stopresult)

Stops the child: asks it to exit, waits up to `grace`, and kills it
when it has not.

The child is sent `process.Terminate` and given until `grace` has
elapsed or `deadline` passes, whichever is first. When it exits in that
time the result is `Stopped`. Otherwise it is sent `process.Kill` and
waited for until `deadline`, giving `Killed`. A `grace` of zero or less
goes straight to the kill. Even when `deadline` has already passed, the
child is waited for up to a further second after the kill, so a child
the kill ended is still `Killed`.

`KillTimedOut` leaves the process running and undisposed, since a kill
is not always immediate. There is no `CancelToken`: a stop is cleanup,
and is not itself cancelled, by a token or with the task that asked for
it. A child started with `process.OwnGroup`
takes its group with it. A signal or wait that fails is an `Err`, and so
is stopping a child that has already been collected.

[Source of `terminateUntil`](../../stdlib/process_async.mdk#L505)

