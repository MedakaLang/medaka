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
  SpawnOptions(..), StartError(..), rootDir, start
}

quiet : SpawnOptions
quiet = SpawnOptions {
  arguments = [],
  workDir = rootDir,
  environment = [],
  stdin = Null,
  stdout = Null,
  stderr = Null,
  group = SameGroup,
}

explain : StartError t -> String
explain (StartRejected (SpawnFailed ExecImage e)) =
  "the program could not be run (\{e.message})"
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
the program could not be run (no such file or directory)
refused: the program is not an absolute path; `fs.findProgram` looks a name up in PATH
```

Every field of the record says something, and the reason is the rule the module
is built on: **a child inherits nothing it is not given.**

- The program is an absolute path. There is no search of `PATH` and no shell, so
  the second call above is refused before anything is started.
- `arguments` is the arguments after the program name.
- `workDir` is the directory the child starts in: `rootDir`, `ownDir ()` or the
  answer of `workDirAt dir`. `rootDir` is `/`, and `ownDir ()` is this program's own
  current directory. `workDirAt dir` names another absolute directory, answers an
  `Err` when there is no directory at it, and carries `FileRead dir` in its row.
  It resolves the links on `dir` then; the launch follows none, and fails at
  `Chdir` when a name on the resolved path has become a link since.
- `environment` is the child's entire environment. The empty list means no variables at
  all, not a copy of this program's.
- `stdin`, `stdout` and `stderr` are each `Piped`, a pipe this program reads or
  writes, `Null`, or `Inherit`, this program's own stream. `spawnOptions` starts
  from `Inherit` for all three, so a child started from it reads this program's
  input and writes to its terminal until a field says otherwise. No other open
  file reaches the child.

What a child can see and touch is written down at the place it is started.
Nothing arrives by accident.

The two failures above are different kinds. A program that does not exist is a
`SpawnFailed` at the `ExecImage` step, carrying the host's error as an `IoError`. It is
an `Err` from `start`, and is not confused with a program that started and then
exited with a failing status. Options that break the rules are an `InvalidSpawn`,
reported before any child exists.

## A conversation

Here a program starts `tr`, sends it a line, and reads the translation back:

```medaka
import async.{Async, liftIO}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
import bytes as B
import process.{
  ExitStatus(..), GroupChoice(..), OutputStream(..), PipeChoice(..),
  SpawnOptions(..), closeStdin, dispose, rootDir, start
}
import process_async.{
  ReadResult(..), WaitResult(..), WriteResult(..), readUntil, waitUntil,
  writeUntil
}
import time.duration.{seconds}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

options : SpawnOptions
options = SpawnOptions {
  arguments = ["a-z", "A-Z"],
  workDir = rootDir,
  environment = [],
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
  deadline <- Deadline.after (seconds 5)
  token <- CancelToken.new ()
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

A `Deadline` is a point in time, made with `Deadline.after`. The example makes
one, five seconds out, and passes it to all three operations. It is not five
seconds for each. A deadline does not start over, so the whole conversation has
five seconds, however the time is divided between writing, reading and waiting.
`Deadline` comes from the `async.deadline` module.

A `CancelToken` is a flag that stops operations from outside. It comes from the
`async.cancel_token` module and is made with `CancelToken.new`. Any task holding
the token can call `CancelToken.cancel` on it, and every operation that was given
the token stops, unless it has done all it was asked: a write whose last byte
has gone out answers that it finished. One token shared by all of a child's operations is how a "stop" request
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
  rootDir, start
}
import async.deadline.{Deadline}
import process_async.{StopResult(..), terminateUntil}
import time.duration.{millis, seconds}

say : String -> Async <Stdout | e> Unit
say s = liftIO (_ => putStrLn s)

sleeper : SpawnOptions
sleeper = SpawnOptions {
  arguments = ["60"],
  workDir = rootDir,
  environment = [],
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
      deadline <- Deadline.after (seconds 5)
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

## Many children, a few at a time

A script that runs two thousand commands must not start two thousand children
together. `concurrentAtMost` from the `async` module is `concurrent` with a limit:
it runs a list of tasks with at most that many started and unfinished at once,
starts them in the order of the list, and returns their results in that order.
This program runs five shell commands, two at a time, and reports how each one
ended:

```medaka
import async.{Async, concurrentAtMost, liftIO}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
import list.{zip}
import process.{
  ExitStatus(..), GroupChoice(..), PipeChoice(..), SpawnOptions(..), dispose,
  rootDir
}
import process_async.{StartResult(..), WaitResult(..), startUntil, waitUntil}
import time.duration.{seconds}

shell : String -> SpawnOptions
shell script = SpawnOptions {
  arguments = ["-c", script],
  workDir = rootDir,
  environment = [],
  stdin = Null,
  stdout = Null,
  stderr = Null,
  group = SameGroup,
}

describe : Result e WaitResult -> String
describe (Ok (ChildExited (Exited code))) = "exit \{code}"
describe (Ok (ChildExited (Signalled sig _))) = "signal \{sig}"
describe _ = "not finished"

statusOf : String -> Async <Clock, Exec "/bin/sh" | e> String
statusOf script = defer
  deadline <- Deadline.after (seconds 10)
  token <- CancelToken.new ()
  started <- startUntil "/bin/sh" (shell script) deadline token
  match started
    Ok (Started child) => defer
      ended <- waitUntil child deadline token
      liftIO (_ => bestEffort "nothing to do if it fails" (dispose child))
      deferPure (describe ended)
    _ => deferPure "did not start"

main : Async <Clock, Exec "/bin/sh", Stdout> Unit
main = defer
  let scripts = ["exit 0", "sleep 1; exit 3", "exit 7", "kill -9 $$", "exit 1"]
  statuses <- concurrentAtMost 2 (map statusOf scripts)
  liftIO (_ => each ((s, r) => println "\{s}: \{r}") (zip scripts statuses))
```

The policy that lets it run grants the three effects in the row of `main`:

```toml
[agent.capabilities]
Clock = true
Stdout = true
Exec = ["/bin/sh"]
```

```
$ medaka run --policy policy.toml pool.mdk
exit 0: exit 0
sleep 1; exit 3: exit 3
exit 7: exit 7
kill -9 $$: signal 9
exit 1: exit 1
```

`statusOf` is one task for one command: it starts the child, waits for it and
disposes of it. `concurrentAtMost 2` takes the five tasks and keeps two of them
going. The third command starts as soon as the first or the second has finished,
and so on down the list. The results are in the order of the commands, not the
order in which they finished, so the slow second command is still second. A limit
below 1 is taken as 1, and a limit as large as the list is `concurrent`.

Two things in the program are there for reasons the compiler will not volunteer.

- **Give a helper that returns an `Async` a signature with an open row.** Without
  one, the row of a helper is inferred from the steps it performs and closed
  there. `<Clock, Stdout>` inferred for a helper cannot then be used in a program
  that also performs `Stderr`: the check reports `effect index mismatch`. Written
  as `Async <Clock, Exec "/bin/sh" | e> String`, `statusOf` fits under any program
  that performs at least those effects.
- **Import only the types you use from `process` and `process_async`.** Both
  modules define a constructor called `Read`. A module that imports both
  constructors, with `ProcessOperation(..)` and `ReadResult(..)`, is told at each
  use of `Read` that it is `` brought into scope by both `process` and `process_async` ``,
  and writing the module name in front, `P.Read`, does not settle it. Import the
  types the program matches on by name, as the program above does, and leave a
  module's constructors out of the import when only the other module's are used.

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
