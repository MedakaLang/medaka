# Concurrency III: Child Processes

`runCommand` runs a program, waits for it to finish, and hands back everything it
printed. That covers most scripts, and
[the guide](../guide/11-writing-scripts.md#run-a-command-and-compare-outputs)
shows it. It does not cover a child that runs for a long time, one that the
program talks to while it runs, or one that has to be stopped. Those need a
handle on the running process, and that is what the
[`process`](../stdlib/process.md) and
[`process_async`](../stdlib/process_async.md) modules provide.

This chapter builds on [tasks](concurrency-1-tasks.md): reading from a child and
waiting for it are operations that park, with a time limit, like the socket
operations of the [previous chapter](concurrency-2-sockets.md).

Child processes work on Linux, in a program built with `medaka build` and under
`medaka run --policy <file>` when the policy grants `Exec` for the program.
Without a policy `medaka run` refuses a program that reaches them, and on
another platform every operation answers with an `Unsupported` error.

## Starting a child

A child is described by a `SpawnOptions` record and started with `start`:

```medaka
import process.{
  GroupChoice(..), PipeChoice(..), ProcessError(..), ProcessOperation(..),
  SpawnOptions(..), StartError(..), start
}

quiet : SpawnOptions
quiet = SpawnOptions {
  argv = [],
  cwd = "/",
  env = [],
  stdin = Null,
  stdout = Null,
  stderr = Null,
  group = SameGroup,
}

explain : StartError t -> String
explain (StartRejected (SpawnFailed ExecImage code _)) =
  "the program could not be run (error \{code})"
explain (StartRejected (InvalidSpawn message)) = "refused: \{message}"
explain (StartRejected _) = "start failed"
explain (StartCleanupPending _ _) = "start failed, cleanup pending"

main =
  match start "/no/such/program" quiet
    Ok _ => println "started"
    Err e => println (explain e)
  match start "relative/path" quiet
    Ok _ => println "started"
    Err e => println (explain e)
```

```
$ medaka build missing.mdk -o missing
built missing.mdk -> missing
$ ./missing
the program could not be run (error 2)
refused: the program is not an absolute path; `fs.findProgram` looks a name up in PATH
```

Every field of the record is required, and the reason is the rule the module is
built on: **a child inherits nothing.**

- The program is an absolute path. There is no search of `PATH` and no shell, so
  the second call above is refused before anything is started.
- `argv` is the arguments after the program name.
- `cwd` is the child's working directory, also an absolute path.
- `env` is the child's entire environment. The empty list means no variables at
  all, not a copy of this program's.
- `stdin`, `stdout` and `stderr` are each `Piped`, a pipe this program reads or
  writes, or `Null`. The child never shares this program's terminal.

What a child can see and touch is written down at the place it is started.
Nothing arrives by accident.

The two failures above are different kinds. A program that does not exist is a
`SpawnFailed` at the `ExecImage` step, carrying the host's error number. It is
an `Err` from `start`, and is not confused with a program that started and then
exited with a failing status. Options that break the rules are an `InvalidSpawn`,
reported before any child exists.

## A conversation

Here a program starts `tr`, sends it a line, and reads the translation back:

```medaka
import async.{Async, liftIO}
import bytes as B
import process.{
  ExitStatus(..), GroupChoice(..), OutputStream(..), PipeChoice(..),
  SpawnOptions(..), closeStdin, dispose, start
}
import process_async.{
  ReadResult(..), WaitResult(..), WriteResult(..), after, newCancelToken,
  readUntil, waitUntil, writeUntil
}
import time.{seconds}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

options : SpawnOptions
options = SpawnOptions {
  argv = ["a-z", "A-Z"],
  cwd = "/",
  env = [],
  stdin = Piped,
  stdout = Piped,
  stderr = Null,
  group = SameGroup,
}

describe : ExitStatus -> String
describe (Exited code) = "exited with \{code}"
describe (Signalled sig _) = "killed by signal \{sig}"

converse : Process p -> Async <Clock, Exec p, Stdout | e> Unit
converse child = defer
  deadline <- after (seconds 5)
  let token = newCancelToken ()
  wrote <- writeUntil child (B.encodeUtf8 "hello, child") deadline token
  match wrote
    Ok (Written n) => say "wrote \{n} bytes"
    _ => say "write did not finish"
  liftIO (_ => bestEffort "the child may have exited" (closeStdin child))
  got <- readUntil child ChildStdout 4096 deadline token
  match got
    Ok (Read bytes) => say (optionOr "(not text)" (B.decodeUtf8 bytes))
    Ok EndOfStream => say "no output"
    _ => say "read did not finish"
  ended <- waitUntil child deadline token
  match ended
    Ok (ChildExited status) => say (describe status)
    _ => say "the child is still running"
  liftIO (_ => bestEffort "nothing to do if it fails" (dispose child))

main : Async <Clock, Exec "/usr/bin/tr", Stdout> Unit
main = defer
  started <- liftIO (_ => start "/usr/bin/tr" options)
  match started
    Ok child => converse child
    Err _ => say "could not start tr"
```

```
$ medaka build upper.mdk -o upper
built upper.mdk -> upper
$ ./upper
wrote 12 bytes
HELLO, CHILD
exited with 0
```

`converse` is the whole life of a child, in the order it usually goes.

1. **Write.** `writeUntil` sends all of the bytes to the child's standard input,
   parking whenever the pipe is full.
2. **Close its input.** `tr` reads until end of input, and it only sees that when
   the pipe is closed. Forgetting `closeStdin` is the usual reason a child
   appears to hang.
3. **Read.** `readUntil` parks until the child has written something and returns
   one chunk, up to the limit given. It is one read, not the whole output. A
   child that prints a lot is read in a loop that ends at `EndOfStream`.
4. **Wait.** `waitUntil` parks until the child has exited and gives its status.
5. **Dispose.** `dispose` releases the handle and closes what is left of the
   pipes.

The last step is not optional. A `Process` is owned by whoever started it, and
it stays that way until it is disposed. `dispose` only succeeds once the child
has exited, which is why it comes after the wait. The two `bestEffort` calls say
that the program has nothing better to do if closing or disposing fails, and
state the reason, as the prelude asks of anyone discarding a `Result`.

## Deadlines and cancellation

Every waiting operation takes two extra arguments, and they are how a program
stays in control of a child that misbehaves.

A `Deadline` is a point in time, made with `after`. The example makes one, five
seconds out, and passes it to all three operations. It is not five seconds for
each. A deadline does not start over, so the whole conversation has five seconds,
however the time is divided between writing, reading and waiting.

A `CancelToken` is a flag that stops operations from outside. Any task holding
the token can call `cancel` on it, and every operation that was given the token
stops. One token shared by all of a child's operations is how a "stop" request
from elsewhere in the program reaches a task that is parked on a read.

An operation that is stopped says so in its result. A read returns
`ReadTimedOut` or `ReadCancelled` in place of `Read`. A write returns
`WriteTimedOut` or `WriteCancelled`, each with the number of bytes that had
already gone out, so the caller knows where it stopped. These are `Ok` results,
since nothing went wrong with the child. `Err` is kept for failures of the
operation itself.

When a deadline has passed and the token is cancelled at the same moment,
cancellation is the one reported.

## Stopping a child

A child that will not finish on its own has to be stopped, and stopped in a way
that does not leave it behind. `terminateUntil` does it in two stages:

```medaka
import async.{Async, liftIO}
import process.{
  ExitStatus(..), GroupChoice(..), PipeChoice(..), SpawnOptions(..), dispose,
  start
}
import process_async.{StopResult(..), after, terminateUntil}
import time.{millis, seconds}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

sleeper : SpawnOptions
sleeper = SpawnOptions {
  argv = ["60"],
  cwd = "/",
  env = [],
  stdin = Null,
  stdout = Null,
  stderr = Null,
  group = OwnGroup,
}

main : Async <Clock, Exec "/bin/sleep", Stdout> Unit
main = defer
  started <- liftIO (_ => start "/bin/sleep" sleeper)
  match started
    Err _ => say "could not start sleep"
    Ok child => defer
      deadline <- after (seconds 5)
      stopped <- terminateUntil child (millis 500) deadline
      match stopped
        Ok (Stopped (Signalled sig _)) => say "stopped by signal \{sig}"
        Ok (Stopped (Exited code)) => say "exited with \{code}"
        Ok (Killed _) => say "had to be killed"
        Ok KillTimedOut => say "still running"
        Err _ => say "stop failed"
      liftIO (_ => bestEffort "nothing to do if it fails" (dispose child))
```

```
$ medaka build stop.mdk -o stop
built stop.mdk -> stop
$ ./stop
stopped by signal 15
```

`sleep 60` would have run for a minute. `terminateUntil` first asks it to exit
and waits up to the grace period, 500 milliseconds here. A child that exits in
that time gives `Stopped`, with its status: this one was ended by the
termination signal, number 15. A child that ignores the request is killed and
waited for until the deadline, giving `Killed`. Only if it is still running
after that is the answer `KillTimedOut`, and then the process is still owned and
not yet disposed.

The `group` field matters here. A child started with `OwnGroup` leads a process
group of its own, and stopping it stops the group: the programs it started go
with it. With `SameGroup` only the child itself is signalled, and anything it
started is left running. Use `OwnGroup` for a child that may start others.

A group is not a cage. A process that deliberately leaves its group is not
stopped with it, and the module does not claim otherwise.

## Reading and writing at once

A pipe holds a limited amount. A child that writes more than that to its output
waits for someone to read it, and a program that writes more than that to the
child's input waits for the child to read. If each side is waiting for the
other, neither moves.

The conversation above avoids this by being small. For a child that takes a
large input and produces a large output, do the two jobs in separate tasks: one
writes and then closes the input, the other reads until `EndOfStream`. Each
parks when its pipe is not ready, and the other runs. `concurrent` from the
first chapter starts both and waits for both.

The deadline is the backstop. An exchange that does stall ends with a timed-out
result instead of a program that never returns.

## The row names the program

`start "/usr/bin/tr" options` performs `<Exec "/usr/bin/tr">`, and a `Process p`
carries the program it was started from in its type, so every later operation is
charged to the same program. The manifest for the first example shows it:

```
$ medaka manifest upper.mdk
[package.capabilities]
Clock = true
Exec = "/usr/bin/tr"
Stdout = true
```

A reviewer can see which programs a tool runs without reading its code, and a
function that claims to be pure cannot start one.

The label records which program is started. It does not limit what that program
does. A child is a separate program with the access of the user who runs it, and
nothing in Medaka's types follows it there.
