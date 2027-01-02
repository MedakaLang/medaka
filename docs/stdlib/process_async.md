# process_async

Child processes under the async scheduler: reads, writes, waits and
launches that park the task until they finish.

Import it in either form:

```
import process_async          -- ProcessAsync.start
import process_async.{start}  -- start
```

Each operation parks the task instead of blocking, so other tasks run
meanwhile. `start` launches a program, `read` and `write` move bytes
through its pipes, `writeAll` writes a whole message, `drain` reads a
pipe to its end, `wait` waits for it to exit, and `terminateUntil` stops
it. The `process` module holds the types they share and the forms that
do not wait. Like `process`, this works in a program built with
`medaka build` and under `medaka run --policy <file>`.

No operation here but `terminateUntil` has a time limit of its own. Put
`async.timeout` or `async.until` around one to bound it. An operation
that the task of the limit runs itself, and that is cut, has not
happened: a `read` has consumed nothing, a `write` has written nothing,
a `wait` leaves the child running, and a `start` has aborted its launch.
The limit also comes first when it is found together with what the
operation waits for. An operation written directly under one limit
tries once before the limit can cut it, also when the limit was reached
before it began, so `timeout (millis 0) (read p ChildStdout 4096)`
answers the bytes that are there without waiting. Under two limits, one
around the other, there is no such try once the outer one is reached.
`writeAll` and `drain` are many steps, and a cut between two of them
loses what they had done so far: their own descriptions say what to use
when that matters.

An operation that has answered has happened, whatever becomes of its
answer. A `async.race` drops the answers of the tasks that lose, and a
limit that cuts a scope drops what a task of the scope had answered, so
bytes read there are gone and a process started there runs on with
nobody holding it. Hold a process with `async.bracket`, whose release
runs once the start has answered, whatever cuts the task afterwards:
`bracket (start program opts) release use`, with a release that ends
the child of an `Ok` and disposes of it.

That one try is also why a loop puts its limit around the whole loop and
not around each step. `until trigger (read p ChildStdout 4096)` written
inside a loop answers bytes for as long as the child keeps writing,
whatever became of the trigger, since each read finds some at its first
try. Around the loop, the limit cuts the task at the next step it
begins. A loop cut that way answers nothing, so what it has to keep, a
count or the bytes so far, goes into a `Ref` in the step after each
operation.

A child's output is read while it runs: each stream is drained in a task
of its own, so a child that fills one pipe while the other is being read
cannot stall, and the child is waited for meanwhile.

```medaka
import async.{run, await, liftIO, timeout}
import async.deadline.{Deadline}
import async.scope.{Scope, scope}
import process.{
  spawnOptions, PipeChoice(..), GroupChoice(..), OutputStream(..), ProcessError,
  ExitStatus, dispose
}
import process_async.{start, drain, wait, terminateUntil, DrainResult}
import time.duration.{millis, seconds}

capture : String ->
  <Clock, Exec "/bin/sh"> Option (Option (Result ProcessError ExitStatus), Result ProcessError DrainResult, Result ProcessError DrainResult)
capture script = run (defer
  let opts = {
    spawnOptions |
    arguments = ["-c", script],
    stdin = Null,
    stdout = Piped,
    stderr = Piped,
    group = OwnGroup,
  }
  started <- start "/bin/sh" opts
  match started
    Ok p => scope (owner => defer
      out <- Scope.spawnTask owner (drain p ChildStdout None)
      err <- Scope.spawnTask owner (drain p ChildStderr None)
      ended <- timeout (seconds 10) (wait p)
      limit <- Deadline.after (seconds 5)
      _ <- terminateUntil p (millis 500) limit
      o <- await out
      e <- await err
      _ <- liftIO (u => bestEffort "the child has been stopped" (dispose p))
      deferPure (Some (ended, o, e)))
    Err _ => deferPure None)

main = println (debug (capture "echo out; echo err >&2; exit 3"))
```

The limit is on the wait alone. A wait that is cut leaves the child
running, so the example stops it with `terminateUntil` whether or not
it had exited; the streams of a stopped child end, and the two drains
answer what it wrote before the limit.

## Results

### `DrainResult`

```
data DrainResult
  = Drained Bytes
  | DrainLimited Bytes
```

Types: [`Bytes`](bytes.md#bytes-1)

How `drain` ended, with the bytes it read: `Drained` when the stream
ended, or `DrainLimited` when the child wrote more than the limit.

Instances: `Eq`, `Debug`

[Source of `DrainResult`](../../stdlib/process_async.mdk#L116)

## Reading and writing

### `read`

```
read : Process p -> OutputStream -> Int -> Async <Clock, Exec p | e> (Result ProcessError Bytes)
read p stream limit
```

Types: [`Process`](core.md#process), [`OutputStream`](process.md#outputstream), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror), [`Bytes`](bytes.md#bytes-1)

Reads one chunk of at most `limit` bytes from `stream`, parking until
some arrive.

The result is whatever one read delivers, not a whole message: call it
again for more. No bytes at all means the child closed the stream.
`limit` must be from 1 to 65536. A read that is cut has consumed
nothing.

[Source of `read`](../../stdlib/process_async.mdk#L150)

### `write`

```
write : Process p -> Bytes -> Async <Clock, Exec p | e> (Result ProcessError Int)
write p bytes
```

Types: [`Process`](core.md#process), [`Bytes`](bytes.md#bytes-1), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror)

Writes as much of `bytes` as the child's standard input takes at once,
parking until it takes some.

The result is the number of bytes written, which may be fewer than
given; `writeAll` is the form that writes everything. A write that is
cut has written nothing.

[Source of `write`](../../stdlib/process_async.mdk#L179)

### `writeAll`

```
writeAll : Process p -> Bytes -> Async <Clock, Exec p | e> (Result (ProcessError, Int) Unit)
writeAll p bytes
```

Types: [`Process`](core.md#process), [`Bytes`](bytes.md#bytes-1), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror)

Writes all of `bytes` to the child's standard input, parking whenever
the pipe is full.

A failed write reports how many bytes had gone out, in the second half
of its `Err`. A write that has put every byte out answers `Ok`, also
when the task was cancelled while the last of them went.

A write that is cut part of the way has put some of the bytes out, and
nothing says how many: the child holds part of a message. A caller that
has to know writes with `write` in a loop of its own and counts.

[Source of `writeAll`](../../stdlib/process_async.mdk#L225)

### `drain`

```
drain : Process p -> OutputStream -> Option Int -> Async <Clock, Exec p | e> (Result ProcessError DrainResult)
drain p stream limit
```

Types: [`Process`](core.md#process), [`OutputStream`](process.md#outputstream), [`Option`](core.md#option), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror), [`DrainResult`](#drainresult)

Reads `stream` to its end and answers everything it held.

`limit` is the most bytes kept: when the child writes more, reading
stops and the answer is `DrainLimited` with the first `limit` bytes,
with the rest left in the pipe. A limit of zero or less stops at the
first byte, and `None` keeps everything.

A drain that is cut answers nothing, and the bytes it had read are
gone. To keep what a child wrote before a limit, bound the `wait` and
stop the child: its streams then end and the drains answer. A caller
that cannot stop the child reads with `read` in a loop of its own.

To run a child and collect its output, start it with standard output
and standard error piped, drain each stream in a task of its own
(`async.scope.spawnTask`), and `wait` for it: a child that fills a pipe
nobody reads waits for ever.

[Source of `drain`](../../stdlib/process_async.mdk#L267)

## Waiting and stopping

### `wait`

```
wait : Process p -> Async <Clock, Exec p | e> (Result ProcessError ExitStatus)
wait p
```

Types: [`Process`](core.md#process), [`Async`](async.md#async-1), [`Result`](core.md#result), [`ProcessError`](process.md#processerror), [`ExitStatus`](process.md#exitstatus)

Waits for the child to exit.

Only the child itself is waited for. Processes it started may outlive
it. A wait that is cut leaves the child running.

[Source of `wait`](../../stdlib/process_async.mdk#L303)

## Launching

### `start`

```
start : (program : String) -> SpawnOptions -> Async <Clock, Exec program | e> (Result (StartError (LaunchTicket program)) (Process program))
start program opts
```

Types: [`SpawnOptions`](process.md#spawnoptions), [`Async`](async.md#async-1), [`Result`](core.md#result), [`StartError`](process.md#starterror), [`LaunchTicket`](core.md#launchticket), [`Process`](core.md#process)

Starts `program`, parking until the child is running.

The parking form of `process.start`. An `Err` is a launch that failed
on its own, as `process.start` reports it.

A start that is cut, by an `async.timeout` or `async.until` around it,
aborts the launch before the task ends and waits for that to settle, so
the launch leaves no child behind. An abort that keeps failing is given
up after about five seconds, and a child may then remain. A start that
has answered `Ok` has handed the process over: it is the caller's to
stop and dispose of, also when a limit drops the answer on its way, as
the module's introduction describes.

Any number of tasks may be starting a program at one time. The runtime
queues a few launches at once, and a call that finds the queue full
parks until there is room.

[Source of `start`](../../stdlib/process_async.mdk#L361)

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

[Source of `StopResult`](../../stdlib/process_async.mdk#L437)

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
is not always immediate. A stop is cleanup, and is not itself cut with
the task that asked for it: its limits are its own. A child started with
`process.OwnGroup`
takes its group with it. A signal or wait that fails is an `Err`, and so
is stopping a child that has already been collected.

[Source of `terminateUntil`](../../stdlib/process_async.mdk#L460)

