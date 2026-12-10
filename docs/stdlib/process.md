# process

Child processes: starting a program, exchanging bytes with it, and
collecting its exit status.

`start` runs a program and answers a `Process`, a handle the caller owns
until `dispose` releases it. `tryRead` and `tryWrite` move bytes through
the child's pipes, `pollExit` asks whether it has exited, `signal` asks
it to stop, and `closeStdin` ends its input. None of them waits: each
reports what is true now. The `process_async` module adds the waiting
forms, with deadlines and cancellation.

`Process` and `LaunchTicket` are prelude types, in scope without an
import. Each carries the program's path, the one its `Exec` effect names.

The child inherits nothing. The program is an absolute path, run directly
with no shell and no search of `PATH`. Its environment is exactly the
`env` list, and each of its standard streams is either a pipe to this
program or the null device.

To run a command and collect its output in one call, `runCommand` and
`io.runCommandOk` are simpler. Use this module when the child is long
lived, or when the program talks to it while it runs.

The operations work on Linux, in a program built with `medaka build` and
under `medaka run --policy <file>` when the policy grants `Exec` for the
program. Without a policy `medaka run` refuses a program that reaches
them, and on another platform they answer `Unsupported`.

## Spawn options

### `PipeChoice`

```
data PipeChoice
  = Piped
  | Null
```

What one of the child's standard streams is connected to: `Piped` for a
pipe this program reads or writes, `Null` for the null device.

Instances: `Eq`, `Debug`

### `GroupChoice`

```
data GroupChoice
  = SameGroup
  | OwnGroup
```

Whether the child shares this program's process group.

`OwnGroup` makes the child the leader of a new group. A `signal` then
reaches every process in the group. The group ends with its leader: when
the child's exit is collected, by `pollExit` or by a wait of
`process_async`, whatever is left of the group is killed first, with no
time to finish. So the program whose exit matters must be the child
itself: a shell wrapper replaces itself with it, by the shell's exec, and
does not run it as a command. A descendant that leaves the group is not
covered.

Instances: `Eq`, `Debug`

### `ProcessSignal`

```
data ProcessSignal
  = Terminate
  | Kill
```

The signals `signal` can deliver: `Terminate` asks the child to exit,
and `Kill` ends it without asking.

Instances: `Eq`, `Debug`

### `SpawnOptions`

```
data SpawnOptions
  = SpawnOptions { argv : List String, cwd : String, env : List (String, String), stdin : PipeChoice, stdout : PipeChoice, stderr : PipeChoice, group : GroupChoice }
```

How to start a child.

`argv` holds the arguments after the program name. `cwd` is the child's
working directory, an absolute path. `env` is its whole environment, so
an empty list starts it with no variables. `stdin`, `stdout` and `stderr`
choose each stream's connection, and `group` its process group.

The options are refused with `InvalidSpawn` when the program or `cwd` is
not an absolute path, when any string holds a NUL character, when there
are more than 256 arguments or 256 variables, or when the strings
together come to 64 KiB or more.

Instances: `Eq`, `Debug`

## Results

### `ProcessOperation`

```
data ProcessOperation
  = Validate
  | Pipe
  | Fork
  | Chdir
  | ExecImage
  | Wait
  | Close
  | LaunchHandshake
  | Read
  | Write
  | StreamLookup
```

The step of an operation that failed, carried by `SpawnFailed` and
`StreamFailed`.

`Validate` is checking the options. `Pipe`, `Fork`, `Chdir` and
`ExecImage` are the steps of a launch: connecting the streams, creating
the child, entering its working directory, and running the program.
`LaunchHandshake` is reading the child's report of those steps. The rest
name the operation on a running child.

Instances: `Eq`, `Debug`

### `ProcessError`

```
data ProcessError
  = InvalidSpawn String
  | SpawnFailed ProcessOperation Int String
  | ProcessClosed
  | StillRunning
  | WaitFailed Int String
  | CloseFailed Int String
  | Unsupported String
  | LaunchCancelled
  | InvalidIO String
  | StreamFailed ProcessOperation Int String
  | SubmissionQueueFull
  | ProcessBusy
```

Why a process operation failed.

Where an `Int` and a `String` are carried, the `Int` is the host's error
number (`0` when there is none) and the `String` names the step or host
call that failed, such as `"clone3"`, `"waitid"` or `"child setup"`. It
is not the host's message text: read the number for the reason.

- `InvalidSpawn`: the options were refused before any child was created.
- `SpawnFailed`: a step of the launch failed. A program that does not
exist is `SpawnFailed ExecImage`, not an exit status.
- `ProcessClosed`: the handle has been disposed.
- `StillRunning`: `dispose` was called before the child exited.
- `WaitFailed`, `CloseFailed`: the exit status could not be collected, or
a stream could not be closed.
- `Unsupported`: this platform cannot run child processes.
- `LaunchCancelled`: the launch was ended by `abortStart`.
- `InvalidIO`: a read limit, a write window or a stream number was out
of range.
- `StreamFailed`: a read from or a write to one of the child's pipes
failed.
- `SubmissionQueueFull`: too many launches from `submit` are still
pending.
- `ProcessBusy`: another operation on the same process is in progress.

Instances: `Eq`, `Debug`

### `OutputStream`

```
data OutputStream
  = ChildStdout
  | ChildStderr
```

The two streams a child writes: its standard output and standard error.

Instances: `Eq`, `Debug`

### `ExitStatus`

```
data ExitStatus
  = Exited Int
  | Signalled Int Bool
```

How a child ended: `Exited` with its exit code, or `Signalled` with the
number of the signal that killed it and whether it left a core dump.

Instances: `Eq`, `Debug`

### `StartError`

```
data StartError ticket
  = StartRejected ProcessError
  | StartCleanupPending ProcessError ticket
```

Why `start` produced no process.

`StartRejected` is final: nothing was started, or what was started has
been cleaned up. `StartCleanupPending` hands back a ticket for a child
that may still exist. Keep the ticket and pass it to `retryStart`,
`checkStart` or `abortStart` until one of them settles it.

Instances: `Debug`

### `LaunchProgress`

```
data LaunchProgress process
  = LaunchPending
  | LaunchStarted process
  | LaunchFailed ProcessError
  | LaunchAborted
```

Where a launch stands, as `checkStart` and `abortStart` report it.

`LaunchPending` means it has not settled: ask again. `LaunchStarted`
carries the running process, which the caller now owns. `LaunchFailed`
and `LaunchAborted` are final, and leave nothing to clean up.

Instances: `Debug`

## Starting a process

### `submit`

```
submit : (program : String) -> SpawnOptions -> <Exec program> Result ProcessError (LaunchTicket program)
submit program opts
```

Queues a launch of `program` and answers a ticket for it, without
waiting for the child to be created.

Ask `checkStart` for the outcome, or end the launch with `abortStart`.
The ticket stays the caller's to settle until one of them reports
`LaunchStarted`, `LaunchFailed` or `LaunchAborted`. The queue is bounded,
and an unsettled ticket holds its place in it, so a caller that stops
asking eventually sees `SubmissionQueueFull`.

### `start`

```
start : (program : String) -> SpawnOptions -> <Exec program> Result (StartError (LaunchTicket program)) (Process program)
start program opts
```

Starts `program` and waits until the child is running, or the launch
has failed.

`Ok` carries the process, which the caller owns until `dispose`. The wait
lasts as long as the launch does and has no time limit; `submit` is the
form that does not wait. A running process says nothing about whether the
program has finished starting up.

### `retryStart`

```
retryStart : LaunchTicket p -> <Exec p> Result (StartError (LaunchTicket p)) (Process p)
retryStart ticket
```

Resumes a launch that `start` left unfinished, waiting as `start`
does.

On a ticket whose launch was aborted the result is
`StartRejected LaunchCancelled`.

### `checkStart`

```
checkStart : LaunchTicket p -> <Exec p> Result ProcessError (LaunchProgress (Process p))
checkStart ticket
```

Where the launch behind `ticket` stands, without waiting.

`Err` reports a failure of the check itself. The launch is unchanged and
the caller still holds the ticket.

### `abortStart`

```
abortStart : LaunchTicket p -> <Exec p> Result ProcessError (LaunchProgress (Process p))
abortStart ticket
```

Ends the launch behind `ticket`, killing the child when one was
created.

The result is `LaunchPending` until the child has been collected, so ask
again until it reports `LaunchAborted`. A launch that has already handed
over its process cannot be aborted, and is an `Err`.

## A running process

### `pollExit`

```
pollExit : Process p -> <Exec p> Result ProcessError (Option ExitStatus)
pollExit p
```

The exit status of the child, or `None` while it is still running.

Never waits. Once the child has exited, every later call gives the same
status.

### `closeStdin`

```
closeStdin : Process p -> <Exec p> Result ProcessError Unit
closeStdin p
```

Closes the pipe to the child's standard input, so the child reads end
of input.

Closing it again is not an error.

### `signal`

```
signal : Process p -> ProcessSignal -> <Exec p> Result ProcessError Unit
signal p which
```

Sends a signal to the child, and to its whole group when it was
started with `OwnGroup`.

`Err` when the child has already exited and been collected, or the handle
has been disposed. Nothing is sent in that case.

### `dispose`

```
dispose : Process p -> <Exec p> Result ProcessError Unit
dispose p
```

Releases a process that has exited, closing its remaining pipes.

`Err StillRunning` while the child is running, in which case the handle
is unchanged. Disposing twice is not an error. After it, every other
operation on the handle answers `ProcessClosed`.

## Pipes

### `outputStreamCode`

```
outputStreamCode : OutputStream -> Int
```

The stream number `streamFd` takes for an output stream: `1` for
`ChildStdout` and `2` for `ChildStderr`.

### `tryRead`

```
tryRead : Process p -> OutputStream -> Int -> <Exec p> Result ProcessError (Option Bytes)
tryRead p stream limit
```

Reads up to `limit` bytes the child has written to `stream`, without
waiting.

`None` means nothing is available yet. `Some` of an empty byte string
means the child has closed the stream. `limit` must be from 1 to 65536.

### `tryWrite`

```
tryWrite : Process p -> Bytes -> Int -> Int -> <Exec p> Result ProcessError (Option Int)
tryWrite p bytes offset count
```

Writes `count` bytes of `bytes`, starting at `offset`, to the child's
standard input, without waiting.

The result is the number of bytes written, which may be fewer than
`count`: one call writes at most 65536. `None` means the pipe is full.
`Err InvalidIO` when the window runs outside `bytes`.

### `streamFd`

```
streamFd : Process p -> Int -> <Exec p> Result ProcessError Int
streamFd p stream
```

The descriptor number of one of the child's pipes, for `async.waitRead`
and `async.waitWrite`.

`stream` is `0` for standard input, `1` for standard output and `2` for
standard error. The number is only for waiting: reads and writes go
through `tryRead` and `tryWrite`.

