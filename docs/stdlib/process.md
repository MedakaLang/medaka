# process

Running other programs, to their end or alongside this one.

Import it in either form:

```
import process        -- Process.run
import process.{run}  -- run
```

`run` runs a program to its end and gives back its output and how it ended.
Its options include the working directory, the environment, the input and a
time limit. `runAttached` runs one on this program's own terminal, as an
editor needs. Where no option is needed, `io.runCommandOk` takes only the
command and its arguments.

```medaka
import process.{inheritOptions, run}

main : <Exec "git", FileRead, Clock, Env, Stdout, Stderr> Unit
main =
  let opts = { inheritOptions () | arguments = ["status", "--short"] }
  let result = resultOrPanic "git" (run "git" opts)
  putStr result.out
  ePutStr result.err
```

On Linux a program started by a built one can do only what the effect row of
the main function grants, and under `medaka run --policy` only what the
policy grants. Here git can read the repository because the row names
`FileRead`, which nothing in the program itself performs. Without it the
program still compiles, and git reports "not a git repository". Write the
signature of the main function with the `FileRead`, `FileWrite` and `Net`
that the child needs.

`medaka run` refuses a program that starts another one, unless a policy
grants it: `medaka run --policy <file>`, with the program to start under
`Exec`. A program built with `medaka build` needs no policy. The operations
here work on Linux, and answer `Unsupported` on another platform.

The rest of the module is for a child that this program talks to while it
runs. `start` runs a program and answers a `Process`, a handle the caller
owns until `dispose` releases it. `tryRead` and `tryWrite` move bytes
through the child's pipes, `pollExit` asks whether it has exited, `signal`
asks it to stop, and `closeStdin` ends its input. None of them waits: each
reports what is true now. The `process_async` module adds the waiting
forms, with deadlines and cancellation.

`Process` and `LaunchTicket` are prelude types, in scope without an
import. Each carries the program's path, the one its `Exec` effect names.

`start` needs the program's absolute path, and runs it directly, with no
shell and no search of `PATH`. `run` and `runAttached` also accept a name
such as `"git"`. An `Exec` bound holds of the file that would run, with
links resolved.

The child inherits nothing it is not given. Its environment is exactly the
`environment` list, and each of its standard streams is a pipe to this
program, the null device, or with `Inherit` this program's own stream,
which is what `spawnOptions` starts from. No other open file reaches it.

[Child processes](../advanced/concurrency-3-processes.md) explains how to
talk to a running program and how to stop it.

## Spawn options

### `PipeChoice`

```
data PipeChoice
  = Piped
  | Null
  | Inherit
  | ToStdout
```

What one of the child's standard streams is connected to: `Piped` for a
pipe this program reads or writes, `Null` for the null device, and
`Inherit` for the same stream of this program, such as its terminal. A
stream this program does not have open is given to the child as the null
device.

`ToStdout`, for `stderr` only, sends the child's standard error wherever
its standard output goes, as `2>&1` does in a shell, so the two arrive in
the order the child writes them. It is refused with `InvalidSpawn` for
`stdin` or `stdout`.

Instances: `Eq`, `Debug`

[Source of `PipeChoice`](../../stdlib/process.mdk#L74)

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

[Source of `GroupChoice`](../../stdlib/process.mdk#L91)

### `ProcessSignal`

```
data ProcessSignal
  = Terminate
  | Kill
```

The signals `signal` can deliver: `Terminate` asks the child to exit,
and `Kill` ends it without asking.

Instances: `Eq`, `Debug`

[Source of `ProcessSignal`](../../stdlib/process.mdk#L95)

### `WorkDir`

```
data WorkDir  -- abstract: the constructors are not exported
```

The directory a child starts in.

There are three, and no other way to make one: the root (`rootDir`), this
program's own current directory (`ownDir`), and a directory named under
`FileRead` (`workDirAt`). A launch is told whether its directory could be
entered, so a path given to it freely would say, under `Exec` alone,
whether that path exists and is a directory.

A `WorkDir` from `workDirAt` holds the directory's path with every link
resolved, as it was when the value was made. A launch enters the directory
at that path and follows no link on it: where a name on the path has become
a link since, the launch fails at `Chdir` and starts nothing. A directory
moved into that same path in between is the one entered. A `WorkDir` from
`ownDir` is this program's own directory itself, whatever its path.

Instances: `Eq`, `Debug`

[Source of `WorkDir`](../../stdlib/process.mdk#L114)

### `rootDir`

```
rootDir : WorkDir
```

Types: [`WorkDir`](#workdir)

The root directory, which every child can start in.

```medaka
> workDirPath rootDir
"/"
```

[Source of `rootDir`](../../stdlib/process.mdk#L120)

### `ownDir`

```
ownDir : Unit -> <Env> WorkDir
```

Types: [`WorkDir`](#workdir)

This program's own current directory, or the root when it cannot be
read, for instance because it has been removed.

A launch enters the directory this program is in, and reads no path to
find it: where that directory has been removed since, the child starts in
the removed directory. `workDirPath` gives the path as text, in which a
byte that is not valid UTF-8 reads as U+FFFD.

The value equals another answer of `ownDir` for the same path, and no
`rootDir` or answer of `workDirAt`, which are paths.

[Source of `ownDir`](../../stdlib/process.mdk#L134)

### `workDirAt`

```
workDirAt : (dir : String) -> <FileRead dir> Result IoError WorkDir
workDirAt dir
```

Types: [`Result`](core.md#result), [`IoError`](io_error.md#ioerror), [`WorkDir`](#workdir)

The directory at `dir`, an absolute path, for a child to start in.

`Err` when `dir` is not an absolute path, does not exist or is not a
directory. The row names `dir`, so a policy bounds the directories a
program may start children in as it bounds the files it reads. Links on
`dir` are resolved here, under that row, and `workDirPath` gives the
resolved path. A resolved path that is not valid UTF-8 cannot be kept as
text, and is an `Err` of kind `io_error.InvalidData`; so is one that holds
U+FFFD, unless `dir` is that path itself.

```medaka
import process.{run, runOptions, workDirAt}

-- git may read files only because this row says so.
main : <Exec "git", FileRead, Clock, Env, Stdout, Stderr> Unit
main =
  let dir = resultOrPanic "site" (workDirAt "/srv/site")
  let opts = { runOptions | workDir = dir, arguments = ["status"] }
  let result = resultOrPanic "git" (run "git" opts)
  putStr result.out
  ePutStr result.err
```

[Source of `workDirAt`](../../stdlib/process.mdk#L162)

### `workDirPath`

```
workDirPath : WorkDir -> String
```

Types: [`WorkDir`](#workdir)

The path of a `WorkDir`.

```medaka
> workDirPath spawnOptions.workDir
"/"
```

[Source of `workDirPath`](../../stdlib/process.mdk#L190)

### `SpawnOptions`

```
data SpawnOptions
  = SpawnOptions { arguments : List String, workDir : WorkDir, environment : List (String, String), stdin : PipeChoice, stdout : PipeChoice, stderr : PipeChoice, group : GroupChoice }
```

Types: [`WorkDir`](#workdir), [`PipeChoice`](#pipechoice), [`GroupChoice`](#groupchoice)

How to start a child.

`arguments` holds the arguments after the program name. `workDir` is the
directory the child starts in: `rootDir`, `ownDir ()` or the answer of
`workDirAt`. `environment` is its whole
environment, so an empty list starts it with no variables. `stdin`, `stdout` and `stderr`
choose each stream's connection, and `group` its process group.

The options are refused with `InvalidSpawn` when the program is
not an absolute path, when any string holds a NUL character, or when the
strings together pass the system's limit on a program's arguments and
environment (`ARG_MAX`, commonly 2 MiB).

They are also refused when `environment` has a variable that loads code into
the child, whatever program it runs: one whose name starts with `LD_` or
`DYLD_`, or `GCONV_PATH`. One that this program was started with may be
passed on with the same value, as `inheritOptions` does. Every way of
starting a child applies the same rules.

Instances: `Eq`, `Debug`

[Source of `SpawnOptions`](../../stdlib/process.mdk#L219)

### `spawnOptions`

```
spawnOptions : SpawnOptions
```

Types: [`SpawnOptions`](#spawnoptions)

The options a child starts from: no arguments, the working directory `/`,
an empty environment, this program's own three streams, and this
program's process group.

Update the fields a launch needs:
`{ spawnOptions | arguments = ["-l"], stdout = Piped }`.

```medaka
> spawnOptions.workDir == rootDir
True
> spawnOptions.arguments
[]
```

[Source of `spawnOptions`](../../stdlib/process.mdk#L240)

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

`Validate` is checking the program and the options. `Pipe`, `Fork`, `Chdir` and
`ExecImage` are the steps of a launch: connecting the streams, creating
the child, entering its working directory, and running the program.
`LaunchHandshake` is reading the child's report of those steps. The rest
name the operation on a running child.

Instances: `Eq`, `Debug`

[Source of `ProcessOperation`](../../stdlib/process.mdk#L262)

### `ProcessError`

```
data ProcessError
  = InvalidSpawn String
  | SpawnFailed ProcessOperation IoError
  | ProcessClosed
  | StillRunning
  | WaitFailed IoError
  | CloseFailed IoError
  | Unsupported String
  | LaunchCancelled
  | InvalidIO String
  | StreamFailed ProcessOperation IoError
  | SubmissionQueueFull
  | ProcessBusy
```

Types: [`ProcessOperation`](#processoperation), [`IoError`](io_error.md#ioerror)

Why a process operation failed.

`SpawnFailed`, `WaitFailed`, `CloseFailed` and `StreamFailed` carry the
host's failure as an `io_error.IoError`. Its kind is the portable reason,
such as `io_error.NotFound` for a program that does not exist, and its
code is the host's name for it, `"EUNKNOWN"` when the host gave none.
After `launchPaths` its subject is the path the failed step was given.

- `InvalidSpawn`: the options were refused before any child was created.
- `SpawnFailed`: a step of the launch failed. A program that does not
exist is `SpawnFailed ExecImage`, not an exit status. One the caller's
`Exec` authority does not admit is `SpawnFailed Validate` with the kind
`io_error.NotCapable`, and no child is created.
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

Instances: `Eq`, `Debug`, [`Display`](#display-processerror)

[Source of `ProcessError`](../../stdlib/process.mdk#L302)

### `OutputStream`

```
data OutputStream
  = ChildStdout
  | ChildStderr
```

The two streams a child writes: its standard output and standard error.

Instances: `Eq`, `Debug`

[Source of `OutputStream`](../../stdlib/process.mdk#L318)

### `ExitStatus`

```
data ExitStatus
  = Exited Int
  | Signalled Int Bool
```

How a child ended: `Exited` with its exit code, or `Signalled` with the
number of the signal that killed it and whether it left a core dump.

Instances: `Eq`, `Debug`

[Source of `ExitStatus`](../../stdlib/process.mdk#L322)

### `StartError`

```
data StartError ticket
  = StartRejected ProcessError
  | StartCleanupPending ProcessError ticket
```

Types: [`ProcessError`](#processerror)

Why `start` produced no process.

`StartRejected` is final: nothing was started, or what was started has
been cleaned up. `StartCleanupPending` hands back a ticket for a child
that may still exist. Keep the ticket and pass it to `retryStart`,
`checkStart` or `abortStart` until one of them settles it.

Instances: `Debug`, [`Display`](#display-starterror-ticket)

[Source of `StartError`](../../stdlib/process.mdk#L333)

### `LaunchProgress`

```
data LaunchProgress process
  = LaunchPending
  | LaunchStarted process
  | LaunchFailed ProcessError
  | LaunchAborted
```

Types: [`ProcessError`](#processerror)

Where a launch stands, as `checkStart` and `abortStart` report it.

`LaunchPending` means it has not settled: ask again. `LaunchStarted`
carries the running process, which the caller now owns. `LaunchFailed`
and `LaunchAborted` are final, and leave nothing to clean up.

Instances: `Debug`

[Source of `LaunchProgress`](../../stdlib/process.mdk#L342)

### `launchPaths`

```
launchPaths : String -> SpawnOptions -> ProcessError -> ProcessError
launchPaths program opts e
```

Types: [`SpawnOptions`](#spawnoptions), [`ProcessError`](#processerror)

The error, naming the path its failed launch step was given: the working
directory when entering it failed, the program when running it failed or
the caller's authority does not admit it. Any other error is answered as it is.

`start` and `run` already name them; this is for a launch whose outcome
came from `checkStart`, which does not hold the options.

```medaka
> display (launchPaths "/bin/true" spawnOptions (SpawnFailed Chdir (IoError.new IoError.NotFound "no such file or directory")))
"could not start the program: entering its working directory failed: /: no such file or directory"
```

[Source of `launchPaths`](../../stdlib/process.mdk#L529)

## Starting a process

### `submit`

```
submit : (program : String) -> SpawnOptions -> <Exec program> Result ProcessError (LaunchTicket program)
submit program opts
```

Types: [`SpawnOptions`](#spawnoptions), [`Result`](core.md#result), [`ProcessError`](#processerror), [`LaunchTicket`](core.md#launchticket)

Queues a launch of `program` and answers a ticket for it, without
waiting for the child to be created.

Ask `checkStart` for the outcome, or end the launch with `abortStart`.
The ticket stays the caller's to settle until one of them reports
`LaunchStarted`, `LaunchFailed` or `LaunchAborted`. The queue is bounded,
and an unsettled ticket holds its place in it, so a caller that stops
asking eventually sees `SubmissionQueueFull`.

[Source of `submit`](../../stdlib/process.mdk#L558)

### `start`

```
start : (program : String) -> SpawnOptions -> <Exec program> Result (StartError (LaunchTicket program)) (Process program)
start program opts
```

Types: [`SpawnOptions`](#spawnoptions), [`Result`](core.md#result), [`StartError`](#starterror), [`LaunchTicket`](core.md#launchticket)

Starts `program` and waits until the child is running, or the launch
has failed.

`Ok` carries the process, which the caller owns until `dispose`. The wait
lasts as long as the launch does and has no time limit; `submit` is the
form that does not wait. A running process says nothing about whether the
program has finished starting up.

```medaka
import process.{inheritOptions, pid, spawnOptions, start}

-- The row names `FileRead` and `Net` for the server: it reads the files it
-- serves and opens a socket.
main : <Exec "/usr/bin/python3", FileRead, Net, Env, Stdout, Stderr> Unit
main =
  let opts = { spawnOptions |
    arguments = ["-m", "http.server", "--bind", "127.0.0.1", "8000"],
    workDir = (inheritOptions ()).workDir,
  }
  match start "/usr/bin/python3" opts
    Ok server =>
      println "serving as process \{resultOrPanic "pid" (pid server)}"
    Err e =>
      ePutStrLn "no server: \{e}"
      exit 1
```

[Source of `start`](../../stdlib/process.mdk#L601)

### `retryStart`

```
retryStart : LaunchTicket p -> <Exec p> Result (StartError (LaunchTicket p)) (Process p)
retryStart ticket
```

Types: [`LaunchTicket`](core.md#launchticket), [`Result`](core.md#result), [`StartError`](#starterror)

Resumes a launch that `start` left unfinished, waiting as `start`
does.

On a ticket whose launch was aborted the result is
`StartRejected LaunchCancelled`.

[Source of `retryStart`](../../stdlib/process.mdk#L638)

### `checkStart`

```
checkStart : LaunchTicket p -> <Exec p> Result ProcessError (LaunchProgress (Process p))
checkStart ticket
```

Types: [`LaunchTicket`](core.md#launchticket), [`Result`](core.md#result), [`ProcessError`](#processerror), [`LaunchProgress`](#launchprogress)

Where the launch behind `ticket` stands, without waiting.

`Err` reports a failure of the check itself. The launch is unchanged and
the caller still holds the ticket.

[Source of `checkStart`](../../stdlib/process.mdk#L647)

### `abortStart`

```
abortStart : LaunchTicket p -> <Exec p> Result ProcessError (LaunchProgress (Process p))
abortStart ticket
```

Types: [`LaunchTicket`](core.md#launchticket), [`Result`](core.md#result), [`ProcessError`](#processerror), [`LaunchProgress`](#launchprogress)

Ends the launch behind `ticket`, killing the child when one was
created.

The result is `LaunchPending` until the child has been collected, so ask
again until it reports `LaunchAborted`. A launch that has already handed
over its process cannot be aborted, and is an `Err`.

[Source of `abortStart`](../../stdlib/process.mdk#L658)

## A running process

### `pollExit`

```
pollExit : Process p -> <Exec p> Result ProcessError (Option ExitStatus)
pollExit p
```

Types: [`Result`](core.md#result), [`ProcessError`](#processerror), [`Option`](core.md#option), [`ExitStatus`](#exitstatus)

The exit status of the child, or `None` while it is still running.

Never waits. Once the child has exited, every later call gives the same
status.

```medaka
import process.{ExitStatus, ProcessError, pollExit}
import time.{sleep}
import time.duration.{millis}

-- Asks again after a pause, until the child has ended.
waitFor : Process p -> <Exec p, Clock> Result ProcessError ExitStatus
waitFor child = match pollExit child
  Err e => Err e
  Ok (Some status) => Ok status
  Ok None =>
    sleep (millis 20)
    waitFor child
```

[Source of `pollExit`](../../stdlib/process.mdk#L689)

### `closeStdin`

```
closeStdin : Process p -> <Exec p> Result ProcessError Unit
closeStdin p
```

Types: [`Result`](core.md#result), [`ProcessError`](#processerror)

Closes the pipe to the child's standard input, so the child reads end
of input.

Closing it again is not an error.

[Source of `closeStdin`](../../stdlib/process.mdk#L699)

### `signal`

```
signal : Process p -> ProcessSignal -> <Exec p> Result ProcessError Unit
signal p which
```

Types: [`ProcessSignal`](#processsignal), [`Result`](core.md#result), [`ProcessError`](#processerror)

Sends a signal to the child, and to its whole group when it was
started with `OwnGroup`.

`Err` when the child has already exited and been collected, or the handle
has been disposed. Nothing is sent in that case.

```medaka
import process.{ProcessError, ProcessSignal(..), pollExit, signal}
import time.{sleep}
import time.duration.{seconds}

-- Asks the child to exit, and kills it if it is still running two seconds
-- later.
stop : Process p -> <Exec p, Clock> Result ProcessError Unit
stop child = match signal child Terminate
  Err e => Err e
  Ok () =>
    sleep (seconds 2)
    match pollExit child
      Ok None => signal child Kill
      Ok (Some _) => Ok ()
      Err e => Err e
```

[Source of `signal`](../../stdlib/process.mdk#L726)

### `dispose`

```
dispose : Process p -> <Exec p> Result ProcessError Unit
dispose p
```

Types: [`Result`](core.md#result), [`ProcessError`](#processerror)

Releases a process that has exited, closing its remaining pipes.

`Err StillRunning` while the child is running, in which case the handle
is unchanged. Disposing twice is not an error. After it, every other
operation on the handle answers `ProcessClosed`.

[Source of `dispose`](../../stdlib/process.mdk#L735)

## Pipes

### `outputStreamCode`

```
outputStreamCode : OutputStream -> Int
```

Types: [`OutputStream`](#outputstream)

The stream number `streamFd` takes for an output stream: `1` for
`ChildStdout` and `2` for `ChildStderr`.

[Source of `outputStreamCode`](../../stdlib/process.mdk#L743)

### `tryRead`

```
tryRead : Process p -> OutputStream -> Int -> <Exec p> Result ProcessError (Option Bytes)
tryRead p stream limit
```

Types: [`OutputStream`](#outputstream), [`Result`](core.md#result), [`ProcessError`](#processerror), [`Option`](core.md#option), [`Bytes`](bytes.md#bytes-1)

Reads up to `limit` bytes the child has written to `stream`, without
waiting.

`None` means nothing is available yet. `Some` of an empty byte string
means the child has closed the stream. `limit` must be from 1 to 65536.

```medaka
import bytes as B
import bytes.{Bytes}
import list.{reverse}
import process.{OutputStream(..), ProcessError, tryRead}
import time.{sleep}
import time.duration.{millis}

-- Reads on until the child has closed its standard output. The list holds
-- the pieces read so far, the last one first.
readAll : Process p -> List Bytes -> <Exec p, Clock> Result ProcessError Bytes
readAll child pieces = match tryRead child ChildStdout 65536
  Err e => Err e
  Ok None =>
    sleep (millis 5)
    readAll child pieces
  Ok (Some piece) =>
    if B.isEmpty piece then
      Ok (B.concat (reverse pieces))
    else
      readAll child (piece :: pieces)
```

[Source of `tryRead`](../../stdlib/process.mdk#L776)

### `tryWrite`

```
tryWrite : Process p -> Bytes -> Int -> Int -> <Exec p> Result ProcessError (Option Int)
tryWrite p bytes offset count
```

Types: [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`ProcessError`](#processerror), [`Option`](core.md#option)

Writes `count` bytes of `bytes`, starting at `offset`, to the child's
standard input, without waiting.

The result is the number of bytes written, which may be fewer than
`count`: one call writes at most 65536. `None` means the pipe is full.
`Err InvalidIO` when the window runs outside `bytes`.

```medaka
import bytes as B
import bytes.{Bytes}
import process.{ProcessError, closeStdin, tryWrite}
import time.{sleep}
import time.duration.{millis}

-- Sends `input` from `offset` on, then tells the child that it has it all.
sendInput : Process p ->
  Bytes ->
  Int ->
  <Exec p, Clock> Result ProcessError Unit
sendInput child input offset
  | offset == B.length input = closeStdin child
  | otherwise = match tryWrite child input offset (B.length input - offset)
    Err e => Err e
    Ok (Some count) => sendInput child input (offset + count)
    Ok None =>
      sleep (millis 5)
      sendInput child input offset
```

[Source of `tryWrite`](../../stdlib/process.mdk#L814)

### `streamFd`

```
streamFd : Process p -> Int -> <Exec p> Result ProcessError Int
streamFd p stream
```

Types: [`Result`](core.md#result), [`ProcessError`](#processerror)

The descriptor number of one of the child's pipes, for `async.waitRead`
and `async.waitWrite`.

`stream` is `0` for standard input, `1` for standard output and `2` for
standard error. The number is only for waiting: reads and writes go
through `tryRead` and `tryWrite`.

[Source of `streamFd`](../../stdlib/process.mdk#L831)

### `exitFd`

```
exitFd : Process p -> <Exec p> Result ProcessError Int
exitFd p
```

Types: [`Result`](core.md#result), [`ProcessError`](#processerror)

The descriptor that reads as ready once the child has exited, for
`async.waitRead`.

The number is only for waiting: `pollExit` collects the exit, and after
that there is no descriptor and the answer is an `Err`.

[Source of `exitFd`](../../stdlib/process.mdk#L846)

### `pid`

```
pid : Process p -> <Exec p> Result ProcessError Int
pid p
```

Types: [`Result`](core.md#result), [`ProcessError`](#processerror)

The child's operating-system process id, as a process listing shows it.

The answer is `Ok` while the child's exit has not been collected. Once
`pollExit` has returned the exit, or `dispose` has run, it is an `Err`,
because the number may by then name another process.

[Source of `pid`](../../stdlib/process.mdk#L855)

## Running to the end

### `RunOptions`

```
data RunOptions
  = RunOptions { arguments : List String, workDir : WorkDir, environment : List (String, String), input : Option Bytes, timeoutMs : Option Int, outputLimit : Option Int, mergeStderr : Bool }
```

Types: [`WorkDir`](#workdir), [`Option`](core.md#option), [`Bytes`](bytes.md#bytes-1)

What `run` is asked to do, read from `runOptions` and changed field by
field: `{ runOptions | arguments = ["-l"], timeoutMs = Some 5000 }`.

`arguments`, `workDir` and `environment` are the fields of the same names
in `SpawnOptions`: the arguments after the program name, the directory
the child starts in, and its whole environment, so an
empty list starts it with no variables. `input` is the bytes written to
the child's standard input, after which the input is closed, so text is
given as `Some (encodeUtf8 text)`; `None` connects standard input to the
null device. `timeoutMs` is the time limit in
milliseconds, counted from the start of the child; `None` sets no limit,
and a limit of zero or less ends the child at the first look.

`mergeStderr` sends the child's standard error into its standard output,
as `2>&1` does, so the run reads one stream in the order the child wrote
it: what the child writes to either arrives as standard output, and the
run's standard error is empty.

`outputLimit` is the most bytes the run takes from each of the child's
two output streams. When either stream passes it, the child's group is
stopped as at the time limit and the run ends `OutputLimited`, with the
first `outputLimit` bytes of each stream; the rest is read and dropped.
`None` takes everything, and a limit of zero or less stops the child at
its first byte of output.

Instances: `Eq`, `Debug`

[Source of `RunOptions`](../../stdlib/process.mdk#L885)

### `runOptions`

```
runOptions : RunOptions
```

Types: [`RunOptions`](#runoptions)

The options `run` starts from: no arguments, the working directory `/`,
an empty environment, no input, no time limit, no output limit, and the
child's two output streams kept apart.

`inheritOptions ()` starts from the caller's own directory and environment
instead.

```medaka
> runOptions.timeoutMs
None
> runOptions.outputLimit
None
> runOptions.arguments
[]
```

[Source of `runOptions`](../../stdlib/process.mdk#L908)

### `inheritOptions`

```
inheritOptions : Unit -> <Env> RunOptions
```

Types: [`RunOptions`](#runoptions)

`runOptions` with the working directory set to this program's current
directory and the environment set to this program's environment, which
is how a shell starts a command: `{ inheritOptions () | arguments = ["-l"] }`.

When the current directory cannot be read, for instance because it has
been removed, `workDir` stays the root.

```medaka
import env as Env
import process.{RunOptions, inheritOptions}

-- This program's environment, with messages in English and dates and numbers
-- in the plain format.
plainOutput : Unit -> <Env> RunOptions
plainOutput () = { inheritOptions () |
  environment = Env.override [("LC_ALL", "C")] (environment ()),
}
```

[Source of `inheritOptions`](../../stdlib/process.mdk#L938)

### `RunEnd`

```
data RunEnd
  = Ended ExitStatus
  | TimedOut ExitStatus
  | OutputLimited ExitStatus
```

Types: [`ExitStatus`](#exitstatus)

How a run ended, with the status the child ended with: `Ended` for a child
that finished before the time limit, `TimedOut` for one that was still
running when the limit passed and was then stopped, and `OutputLimited`
for one stopped because an output stream passed `outputLimit`. The status
of a stopped child is the signal that stopped it, or an exit code if it
exited as the request arrived.

Instances: `Eq`, `Debug`

[Source of `RunEnd`](../../stdlib/process.mdk#L951)

### `RunResult`

```
data RunResult text
  = RunResult { outcome : RunEnd, out : text, err : text }
```

Types: [`RunEnd`](#runend)

What a run produced: how it ended, and what the child wrote to its
standard output (`out`) and standard error (`err`). After a `TimedOut` the
two hold what was written before the child's group was ended, and after an
`OutputLimited` the first `outputLimit` bytes of each.

Instances: `Eq`, `Debug`

[Source of `RunResult`](../../stdlib/process.mdk#L961)

### `runBytes`

```
runBytes : (program : String) -> RunOptions -> <Exec program, Clock> Result ProcessError (RunResult Bytes)
runBytes program opts
```

Types: [`RunOptions`](#runoptions), [`Result`](core.md#result), [`ProcessError`](#processerror), [`RunResult`](#runresult), [`Bytes`](bytes.md#bytes-1)

Runs `program` to its end and answers how it ended with the bytes it
wrote, as `run` does with text.

The same as `run`, except that `out` and `err` are the child's output
unchanged.

```medaka
import bytes.{writeStderr}
import fs.{writeFileBytes}
import process.{ExitStatus(..), RunEnd(..), inheritOptions, runBytes}

-- git may read files only because this row says so.
main : <Exec "git", FileRead, FileWrite "source.zip", Clock, Env, Stderr> Unit
main =
  let opts =
    { inheritOptions () | arguments = ["archive", "--format=zip", "HEAD"] }
  let result = resultOrPanic "git" (runBytes "git" opts)
  match result.outcome
    Ended (Exited 0) =>
      resultOrPanic "archive" (writeFileBytes "source.zip" result.out)
    _ =>
      writeStderr result.err
      exit 1
```

[Source of `runBytes`](../../stdlib/process.mdk#L1418)

### `runStreaming`

```
runStreaming : (program : String) -> RunOptions -> (OutputStream -> Bytes -> <e> Unit) -> <Exec program, Clock | e> Result ProcessError RunEnd
runStreaming program opts onOutput
```

Types: [`RunOptions`](#runoptions), [`OutputStream`](#outputstream), [`Bytes`](bytes.md#bytes-1), [`Result`](core.md#result), [`ProcessError`](#processerror), [`RunEnd`](#runend)

Runs `program` to its end as `run` does, and hands each piece of its
output to `onOutput` as it is read instead of keeping it.

`onOutput` is called with the stream a piece came from and its bytes, for
every piece, in the order the pieces of that stream were written. The two
streams are separate pipes: between a piece of one and a piece of the
other, the order is the order they were read in, which need not be the
order the child wrote them in. A piece is whatever one read returned, so
a line, or a character of several bytes, can be split across two pieces.

The arguments, working directory, environment, input, time limit, output
limit and process group are those of `run`, and so are the errors. The
answer is how the run ended. After a `TimedOut`, `onOutput` has been
handed what the child wrote before its group was ended, and after an
`OutputLimited` the first `outputLimit` bytes of each stream.

The effect is `Exec program` and `Clock`, with whatever `onOutput`
performs.

```medaka
import bytes.{Bytes, writeStderr, writeStdout}
import process.{OutputStream(..), inheritOptions, runStreaming}

-- Writes the bytes as they are, because a piece can end inside a character.
show : OutputStream -> Bytes -> <Stdout, Stderr> Unit
show ChildStdout piece = writeStdout piece
show ChildStderr piece = writeStderr piece

-- make may read and write files only because this row says so.
main : <Exec "make", FileRead, FileWrite, Clock, Env, Stdout, Stderr> Unit
main =
  let end = resultOrPanic "make" (runStreaming "make" (inheritOptions ()) show)
  println (debug end)
```

[Source of `runStreaming`](../../stdlib/process.mdk#L1465)

### `run`

```
run : (program : String) -> RunOptions -> <Exec program, Clock> Result ProcessError (RunResult String)
run program opts
```

Types: [`RunOptions`](#runoptions), [`Result`](core.md#result), [`ProcessError`](#processerror), [`RunResult`](#runresult)

Runs `program` to its end and answers how it ended, with what it wrote to
its standard output and standard error.

The child runs with the arguments, working directory, environment and
input that `opts` names. Both of its output streams are read while it
runs, so a child that writes a great deal does not wait on this program.
It starts in a process group of its own. When the time limit passes the
group is asked to stop, and killed 200 ms later if it has not; the result
is then `TimedOut` and carries what was written until then. An output
stream that passes `outputLimit` stops the group the same way, and the
result is then `OutputLimited`. A child that ends before either limit
gives `Ended`, and whatever it left running in its group is killed with
it.

`program` is an absolute path, or a name without a `/` such as `"git"`. A
name is looked up in the directories of this program's own `PATH`, as a
shell looks one up and as `runCommand` does, and the file found is the
one that runs and the one an `Exec` bound judges. The child's
`environment` and working directory play no part in the search. A
relative path such as `./tool` is refused: `fs.findProgram` gives its
absolute path.

`Err (SpawnFailed ExecImage _)` when the program does not exist or the
name leads to none, and
another `Err` when the options are refused or a pipe fails. The child's
handle is released on every path. Output that is not UTF-8 is decoded
with U+FFFD in place of each invalid byte, as `bytes.decodeUtf8Lossy`
does; `runBytes` keeps the bytes.

The effect is `Exec program` and `Clock`, so a policy for `medaka run`
grants both.

```medaka
import process.{ExitStatus(..), RunEnd(..), inheritOptions, run}

-- make may read and write files only because this row says so.
main : <Exec "make", FileRead, FileWrite, Clock, Env, Stdout, Stderr> Unit
main =
  let opts =
    { inheritOptions () | arguments = ["test"], timeoutMs = Some 60000 }
  let result = resultOrPanic "make" (run "make" opts)
  match result.outcome
    Ended (Exited 0) => println "passed"
    TimedOut _ =>
      ePutStrLn "stopped after a minute"
      exit 1
    _ =>
      ePutStr result.err
      exit 1
```

[Source of `run`](../../stdlib/process.mdk#L1523)

### `runAttached`

```
runAttached : (program : String) -> RunOptions -> <Exec program, Clock> Result ProcessError RunEnd
runAttached program opts
```

Types: [`RunOptions`](#runoptions), [`Result`](core.md#result), [`ProcessError`](#processerror), [`RunEnd`](#runend)

Runs `program` to its end on this program's own streams, as a shell runs
a command, and answers how it ended.

The child writes straight to this program's standard output and standard
error, and reads its standard input, unless `input` is given, which is
then written to it as in `run`. It stays in this program's process group,
so an interrupt from the terminal reaches both. When the time limit passes
the child alone is asked to stop, and killed 200 ms later if it has not;
the result is then `TimedOut`.

Nothing the child writes passes through this program, so there is no
output to limit: an `outputLimit` is refused with `InvalidSpawn`. The other
errors are those of `run`.

The effect is `Exec program` and `Clock`.

```medaka
import env as Env
import process.{inheritOptions, runAttached}

-- The editor may read and write files only because this row says so.
main : <Exec, FileRead, FileWrite, Clock, Env, Stdout, Stderr> Unit
main =
  let editor = Env.getOr "EDITOR" "vi"
  match runAttached editor { inheritOptions () | arguments = ["notes.txt"] }
    Ok end => println "the editor ended: \{debug end}"
    Err e =>
      ePutStrLn "no editor: \{e}"
      exit 1
```

[Source of `runAttached`](../../stdlib/process.mdk#L1566)

## Instances

### `Display ProcessError`

```
impl Display ProcessError
```

Types: [`Display`](core.md#display), [`ProcessError`](#processerror)

The error as a sentence: the step that failed and, where the host gave
one, its reason.

```medaka
> display (SpawnFailed ExecImage (IoError.new IoError.NotFound "no such file or directory"))
"could not start the program: running it failed: no such file or directory"
> display ProcessBusy
"another operation on this process is in progress"
```

[Source of `Display ProcessError`](../../stdlib/process.mdk#L367)

### `Display (StartError ticket)`

```
impl Display (StartError ticket)
```

Types: [`Display`](core.md#display), [`StartError`](#starterror)

A failed start as a sentence: the `ProcessError` it carries, as its
`display` gives it, and for `StartCleanupPending` that the launch is not
settled yet.

```medaka
> display (StartRejected ProcessBusy : StartError Unit)
"another operation on this process is in progress"
> display (StartCleanupPending LaunchCancelled () : StartError Unit)
"the launch was cancelled; a child may still exist until the launch is settled with retryStart, checkStart or abortStart"
```

[Source of `Display (StartError ticket)`](../../stdlib/process.mdk#L391)

