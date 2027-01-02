# META
source_lines=1600
stages=DESUGAR,MARK
# SOURCE
{- | Running other programs, to their end or alongside this one.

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
   talk to a running program and how to stop it. -}

import bytes.{Bytes, adoptByteBlockUnsafe, lendByteBlockUnsafe}
import bytes as B
import io_error.{IoError(..), fromHostText, kindOf}
import list.{reverse}

-- # Spawn options

{- | What one of the child's standard streams is connected to: `Piped` for a
   pipe this program reads or writes, `Null` for the null device, and
   `Inherit` for the same stream of this program, such as its terminal. A
   stream this program does not have open is given to the child as the null
   device.

   `ToStdout`, for `stderr` only, sends the child's standard error wherever
   its standard output goes, as `2>&1` does in a shell, so the two arrive in
   the order the child writes them. It is refused with `InvalidSpawn` for
   `stdin` or `stdout`. -}
public export data PipeChoice =
  | Piped
  | Null
  | Inherit
  | ToStdout
  deriving (Eq, Debug)

{- | Whether the child shares this program's process group.

   `OwnGroup` makes the child the leader of a new group. A `signal` then
   reaches every process in the group. The group ends with its leader: when
   the child's exit is collected, by `pollExit` or by a wait of
   `process_async`, whatever is left of the group is killed first, with no
   time to finish. So the program whose exit matters must be the child
   itself: a shell wrapper replaces itself with it, by the shell's exec, and
   does not run it as a command. A descendant that leaves the group is not
   covered. -}
public export data GroupChoice = SameGroup | OwnGroup deriving (Eq, Debug)

{- | The signals `signal` can deliver: `Terminate` asks the child to exit,
   and `Kill` ends it without asking. -}
public export data ProcessSignal = Terminate | Kill deriving (Eq, Debug)

{- | The directory a child starts in.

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
   `ownDir` is this program's own directory itself, whatever its path. -}
-- Neither constructor is a failure: one holds a resolved path, the other the
-- path this program's own directory reads as.
-- lint-disable-next-line rule-clone-type
export data WorkDir = WorkDir String | OwnDir String deriving (Eq, Debug)

{- | The root directory, which every child can start in.

   > workDirPath rootDir
   "/" -}
export
rootDir : WorkDir
rootDir = WorkDir "/"

{- | This program's own current directory, or the root when it cannot be
   read, for instance because it has been removed.

   A launch enters the directory this program is in, and reads no path to
   find it: where that directory has been removed since, the child starts in
   the removed directory. `workDirPath` gives the path as text, in which a
   byte that is not valid UTF-8 reads as U+FFFD.

   The value equals another answer of `ownDir` for the same path, and no
   `rootDir` or answer of `workDirAt`, which are paths. -}
export
ownDir : Unit -> <Env> WorkDir
ownDir _ = match currentDir ()
  Ok dir => OwnDir dir
  Err _ => rootDir

{- | The directory at `dir`, an absolute path, for a child to start in.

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
   ``` -}
export
workDirAt : (dir : String) -> <FileRead dir> Result IoError WorkDir
workDirAt dir =
  if not (stringStartsWith "/" dir) then
    Err
      (IoError.newAt
        dir
        IoError.InvalidInput
        "a working directory is an absolute path")
  else match statFile dir
    Ok (_, True, _, _) => match canonicalizePath dir
      Ok resolved =>
        if resolved /= dir && isSome (stringIndexOf "\u{fffd}" resolved) then
          Err
            (IoError.newAt
              dir
              IoError.InvalidData
              "the path it resolves to holds a byte that is not valid UTF-8, or U+FFFD, and is not the path as written")
        else
          Ok (WorkDir resolved)
      Err host => Err (IoError.fromHostTextAt dir host)
    Ok _ => Err (IoError.newAt dir IoError.NotADirectory "not a directory")
    Err host => Err (IoError.fromHostTextAt dir host)

{- | The path of a `WorkDir`.

   > workDirPath spawnOptions.workDir
   "/" -}
export
workDirPath : WorkDir -> String
workDirPath (WorkDir dir) = dir
workDirPath (OwnDir dir) = dir

-- What a launch is handed for its directory: a resolved path, or `.` for this
-- program's own directory, which the launch opens as the directory it is.
launchDir : WorkDir -> String
launchDir (WorkDir dir) = dir
launchDir (OwnDir _) = "."

{- | How to start a child.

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
   starting a child applies the same rules. -}
public export data SpawnOptions = SpawnOptions {
  arguments : List String,
  workDir : WorkDir,
  environment : List (String, String),
  stdin : PipeChoice,
  stdout : PipeChoice,
  stderr : PipeChoice,
  group : GroupChoice,
} deriving (Eq, Debug)

{- | The options a child starts from: no arguments, the working directory `/`,
   an empty environment, this program's own three streams, and this
   program's process group.

   Update the fields a launch needs:
   `{ spawnOptions | arguments = ["-l"], stdout = Piped }`.

   > spawnOptions.workDir == rootDir
   True
   > spawnOptions.arguments
   [] -}
export
spawnOptions : SpawnOptions
spawnOptions = SpawnOptions {
  arguments = [],
  workDir = rootDir,
  environment = [],
  stdin = Inherit,
  stdout = Inherit,
  stderr = Inherit,
  group = SameGroup,
}

-- # Results

{- | The step of an operation that failed, carried by `SpawnFailed` and
   `StreamFailed`.

   `Validate` is checking the program and the options. `Pipe`, `Fork`, `Chdir` and
   `ExecImage` are the steps of a launch: connecting the streams, creating
   the child, entering its working directory, and running the program.
   `LaunchHandshake` is reading the child's report of those steps. The rest
   name the operation on a running child. -}
public export data ProcessOperation =
  | Validate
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
  deriving (Eq, Debug)

{- | Why a process operation failed.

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
   - `ProcessBusy`: another operation on the same process is in progress. -}
public export data ProcessError =
  | InvalidSpawn String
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
  deriving (Eq, Debug)

-- | The two streams a child writes: its standard output and standard error.
public export data OutputStream = ChildStdout | ChildStderr deriving (Eq, Debug)

{- | How a child ended: `Exited` with its exit code, or `Signalled` with the
   number of the signal that killed it and whether it left a core dump. -}
public export data ExitStatus =
  | Exited Int
  | Signalled Int Bool
  deriving (Eq, Debug)

{- | Why `start` produced no process.

   `StartRejected` is final: nothing was started, or what was started has
   been cleaned up. `StartCleanupPending` hands back a ticket for a child
   that may still exist. Keep the ticket and pass it to `retryStart`,
   `checkStart` or `abortStart` until one of them settles it. -}
public export data StartError ticket =
  | StartRejected ProcessError
  | StartCleanupPending ProcessError ticket

{- | Where a launch stands, as `checkStart` and `abortStart` report it.

   `LaunchPending` means it has not settled: ask again. `LaunchStarted`
   carries the running process, which the caller now owns. `LaunchFailed`
   and `LaunchAborted` are final, and leave nothing to clean up. -}
public export data LaunchProgress process =
  | LaunchPending
  | LaunchStarted process
  | LaunchFailed ProcessError
  | LaunchAborted

-- A ticket and a process are claims on a child, with no text of their own.
export impl Debug (StartError ticket) where
  debug (StartRejected e) = "StartRejected \{derivedDisplayWrap (debug e)}"
  debug (StartCleanupPending e _) =
    "StartCleanupPending \{derivedDisplayWrap (debug e)} <ticket>"

export impl Debug (LaunchProgress process) where
  debug LaunchPending = "LaunchPending"
  debug (LaunchStarted _) = "LaunchStarted <process>"
  debug (LaunchFailed e) = "LaunchFailed \{derivedDisplayWrap (debug e)}"
  debug LaunchAborted = "LaunchAborted"

{- | The error as a sentence: the step that failed and, where the host gave
   one, its reason.

   > display (SpawnFailed ExecImage (IoError.new IoError.NotFound "no such file or directory"))
   "could not start the program: running it failed: no such file or directory"
   > display ProcessBusy
   "another operation on this process is in progress" -}
export impl Display ProcessError where
  display (InvalidSpawn why) = "the process options were refused: \{why}"
  display (SpawnFailed op e) =
    "could not start the program: \{stepText op} failed: \{display e}"
  display ProcessClosed = "the process handle is closed"
  display StillRunning = "the process is still running"
  display (WaitFailed e) = "could not collect the exit status: \{display e}"
  display (CloseFailed e) = "could not close a process stream: \{display e}"
  display (Unsupported why) = "child processes are not supported here: \{why}"
  display LaunchCancelled = "the launch was cancelled"
  display (InvalidIO why) = "a process stream request was out of range: \{why}"
  display (StreamFailed op e) =
    "\{stepText op} on a process stream failed: \{display e}"
  display SubmissionQueueFull = "too many launches are pending"
  display ProcessBusy = "another operation on this process is in progress"

{- | A failed start as a sentence: the `ProcessError` it carries, as its
   `display` gives it, and for `StartCleanupPending` that the launch is not
   settled yet.

   > display (StartRejected ProcessBusy : StartError Unit)
   "another operation on this process is in progress"
   > display (StartCleanupPending LaunchCancelled () : StartError Unit)
   "the launch was cancelled; a child may still exist until the launch is settled with retryStart, checkStart or abortStart" -}
export impl Display (StartError ticket) where
  display (StartRejected e) = display e
  display (StartCleanupPending e _) =
    "\{display e}; a child may still exist until the launch is settled with retryStart, checkStart or abortStart"

stepText : ProcessOperation -> String
stepText Validate = "checking the program and options"
stepText Pipe = "connecting its streams"
stepText Fork = "creating the child"
stepText Chdir = "entering its working directory"
stepText ExecImage = "running it"
stepText Wait = "waiting for it"
stepText Close = "closing a stream"
stepText LaunchHandshake = "reading its launch report"
stepText Read = "reading"
stepText Write = "writing"
stepText StreamLookup = "finding a stream"

-- The failure the runtime reported as an error number and the name of the
-- step it was in. The numbers are Linux's, the only host that runs children.
-- With no number, the step's name is all there is to say.
hostError : Int -> String -> IoError
hostError number step =
  let code = errnoCode number
  IoError {
    kind = kindOf code,
    code = code,
    subject = None,
    message = hostMessage number step,
  }

hostMessage : Int -> String -> String
hostMessage 0 step = step
hostMessage _ "interpreter missing" =
  "the file exists; the interpreter its #! line names was not found"
-- The kernel's profile of the run refused it, which the runtime says in full.
hostMessage 13 step
  | stringStartsWith "permission denied: " step = step
hostMessage number _ = errnoText number

errnoCode : Int -> String
errnoCode 1 = "EPERM"
errnoCode 2 = "ENOENT"
errnoCode 4 = "EINTR"
errnoCode 5 = "EIO"
errnoCode 7 = "E2BIG"
errnoCode 8 = "ENOEXEC"
errnoCode 9 = "EBADF"
errnoCode 10 = "ECHILD"
errnoCode 11 = "EAGAIN"
errnoCode 12 = "ENOMEM"
errnoCode 13 = "EACCES"
errnoCode 20 = "ENOTDIR"
errnoCode 21 = "EISDIR"
errnoCode 22 = "EINVAL"
errnoCode 23 = "ENFILE"
errnoCode 24 = "EMFILE"
errnoCode 26 = "ETXTBSY"
errnoCode 32 = "EPIPE"
errnoCode 36 = "ENAMETOOLONG"
errnoCode 40 = "ELOOP"
errnoCode _ = "EUNKNOWN"

errnoText : Int -> String
errnoText 1 = "operation not permitted"
errnoText 2 = "no such file or directory"
errnoText 4 = "interrupted"
errnoText 5 = "input/output error"
errnoText 7 = "argument list too long"
errnoText 8 = "not an executable format"
errnoText 9 = "bad file descriptor"
errnoText 10 = "no child processes"
errnoText 11 = "resource temporarily unavailable"
errnoText 12 = "out of memory"
errnoText 13 = "permission denied"
errnoText 20 = "not a directory"
errnoText 21 = "is a directory"
errnoText 22 = "invalid argument"
errnoText 23 = "too many open files in the system"
errnoText 24 = "too many open files"
errnoText 26 = "text file busy"
errnoText 32 = "broken pipe"
errnoText 36 = "file name too long"
errnoText 40 = "too many levels of symbolic links"
errnoText number = "host error \{number}"

choice : PipeChoice -> Int
choice Piped = 0
choice Null = 1
choice Inherit = 2
choice ToStdout = 3

groupCode : GroupChoice -> Int
groupCode SameGroup = 0
groupCode OwnGroup = 1

signalCode : ProcessSignal -> Int
signalCode Terminate = 0
signalCode Kill = 1

rawError : (Int, Int, String) -> ProcessError
rawError (0, _, msg) = InvalidSpawn msg
rawError (1, e, msg) = SpawnFailed Pipe (hostError e msg)
rawError (2, e, msg) = SpawnFailed Fork (hostError e msg)
rawError (3, e, msg) = SpawnFailed Chdir (hostError e msg)
rawError (4, e, msg) = SpawnFailed ExecImage (hostError e msg)
rawError (5, e, msg) = WaitFailed (hostError e msg)
rawError (6, e, msg) = CloseFailed (hostError e msg)
rawError (7, _, msg) = Unsupported msg
rawError (8, _, _) = ProcessClosed
rawError (9, _, _) = StillRunning
rawError (10, _, msg) = Unsupported msg
rawError (11, e, msg) = SpawnFailed LaunchHandshake (hostError e msg)
rawError (12, _, _) = LaunchCancelled
rawError (13, _, msg) = InvalidIO msg
rawError (14, e, msg) = StreamFailed Read (hostError e msg)
rawError (15, e, msg) = StreamFailed Write (hostError e msg)
rawError (16, _, _) = SubmissionQueueFull
rawError (17, _, _) = ProcessBusy
rawError (18, _, msg) =
  SpawnFailed Validate (fromHostText "ENOTCAPABLE: \{msg}")
rawError _ = panic "process: invalid error code"

startResult : (ProcessError -> ProcessError) ->
  Result (Int, Int, String, Option (LaunchTicket p)) (Process p) ->
  Result (StartError (LaunchTicket p)) (Process p)
startResult _ (Ok p) = Ok p
startResult named (Err (op, err, msg, None)) =
  Err (StartRejected (named (rawError (op, err, msg))))
startResult named (Err (op, err, msg, Some ticket)) =
  Err (StartCleanupPending (named (rawError (op, err, msg))) ticket)

{- | The error, naming the path its failed launch step was given: the working
   directory when entering it failed, the program when running it failed or
   the caller's authority does not admit it. Any other error is answered as it is.

   `start` and `run` already name them; this is for a launch whose outcome
   came from `checkStart`, which does not hold the options.

   > display (launchPaths "/bin/true" spawnOptions (SpawnFailed Chdir (IoError.new IoError.NotFound "no such file or directory")))
   "could not start the program: entering its working directory failed: /: no such file or directory" -}
export
launchPaths : String -> SpawnOptions -> ProcessError -> ProcessError
launchPaths _ opts (SpawnFailed Chdir e) =
  SpawnFailed Chdir ({ e | subject = Some (workDirPath opts.workDir) })
launchPaths program _ (SpawnFailed ExecImage e) =
  SpawnFailed ExecImage ({ e | subject = Some program })
launchPaths program _ (SpawnFailed Validate e) =
  SpawnFailed Validate ({ e | subject = Some program })
launchPaths _ _ e = e

progressResult : Result (Int, Int, String) (Int, Option (Process p), Option (Int, Int, String)) ->
  Result ProcessError (LaunchProgress (Process p))
progressResult (Err e) = Err (rawError e)
progressResult (Ok (0, None, None)) = Ok LaunchPending
progressResult (Ok (1, Some p, None)) = Ok (LaunchStarted p)
progressResult (Ok (2, None, Some e)) = Ok (LaunchFailed (rawError e))
progressResult (Ok (3, None, None)) = Ok LaunchAborted
progressResult _ = panic "process: invalid launch progress ABI"

-- # Starting a process

{- | Queues a launch of `program` and answers a ticket for it, without
   waiting for the child to be created.

   Ask `checkStart` for the outcome, or end the launch with `abortStart`.
   The ticket stays the caller's to settle until one of them reports
   `LaunchStarted`, `LaunchFailed` or `LaunchAborted`. The queue is bounded,
   and an unsettled ticket holds its place in it, so a caller that stops
   asking eventually sees `SubmissionQueueFull`. -}
export
submit : (program : String) ->
  SpawnOptions ->
  <Exec program> Result ProcessError (LaunchTicket program)
submit program opts =
  mapErr
    rawError
    (processSubmitRaw
      program
      opts.arguments
      (launchDir opts.workDir)
      opts.environment
      (choice opts.stdin)
      (choice opts.stdout)
      (choice opts.stderr)
      (groupCode opts.group))

{- | Starts `program` and waits until the child is running, or the launch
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
   ``` -}
export
start : (program : String) ->
  SpawnOptions ->
  <Exec program> Result (StartError (LaunchTicket program)) (Process program)
start program opts = launch absoluteOnly program opts

-- How a launch reads its program, a number added to the group's: an absolute
-- path only, or also a name without a `/`, which is looked up in this
-- program's `PATH` before the child exists.
absoluteOnly : Int
absoluteOnly = 0

nameOrAbsolute : Int
nameOrAbsolute = 2

launch : Int ->
  (program : String) ->
  SpawnOptions ->
  <Exec program> Result (StartError (LaunchTicket program)) (Process program)
launch reading program opts =
  startResult
    (launchPaths program opts)
    (processStartRaw
      program
      opts.arguments
      (launchDir opts.workDir)
      opts.environment
      (choice opts.stdin)
      (choice opts.stdout)
      (choice opts.stderr)
      (groupCode opts.group + reading))

{- | Resumes a launch that `start` left unfinished, waiting as `start`
   does.

   On a ticket whose launch was aborted the result is
   `StartRejected LaunchCancelled`. -}
export
retryStart : LaunchTicket p ->
  <Exec p> Result (StartError (LaunchTicket p)) (Process p)
retryStart ticket = startResult identity (processRetryStartRaw ticket)

{- | Where the launch behind `ticket` stands, without waiting.

   `Err` reports a failure of the check itself. The launch is unchanged and
   the caller still holds the ticket. -}
export
checkStart : LaunchTicket p ->
  <Exec p> Result ProcessError (LaunchProgress (Process p))
checkStart ticket = progressResult (processCheckStartRaw ticket)

{- | Ends the launch behind `ticket`, killing the child when one was
   created.

   The result is `LaunchPending` until the child has been collected, so ask
   again until it reports `LaunchAborted`. A launch that has already handed
   over its process cannot be aborted, and is an `Err`. -}
export
abortStart : LaunchTicket p ->
  <Exec p> Result ProcessError (LaunchProgress (Process p))
abortStart ticket = progressResult (processAbortStartRaw ticket)

exitStatus : (Int, Int, Bool) -> ExitStatus
exitStatus (0, code, _) = Exited code
exitStatus (1, sig, core) = Signalled sig core
exitStatus _ = panic "process: invalid exit status ABI"

-- # A running process

{- | The exit status of the child, or `None` while it is still running.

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
   ``` -}
export
pollExit : Process p -> <Exec p> Result ProcessError (Option ExitStatus)
pollExit p = match processPollExitRaw p
  Err e => Err (rawError e)
  Ok status => Ok (map exitStatus status)

{- | Closes the pipe to the child's standard input, so the child reads end
   of input.

   Closing it again is not an error. -}
export
closeStdin : Process p -> <Exec p> Result ProcessError Unit
closeStdin p = mapErr rawError (processCloseStdinRaw p)

{- | Sends a signal to the child, and to its whole group when it was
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
   ``` -}
export
signal : Process p -> ProcessSignal -> <Exec p> Result ProcessError Unit
signal p which = mapErr rawError (processSignalRaw p (signalCode which))

{- | Releases a process that has exited, closing its remaining pipes.

   `Err StillRunning` while the child is running, in which case the handle
   is unchanged. Disposing twice is not an error. After it, every other
   operation on the handle answers `ProcessClosed`. -}
export
dispose : Process p -> <Exec p> Result ProcessError Unit
dispose p = mapErr rawError (processDisposeRaw p)

-- # Pipes

{- | The stream number `streamFd` takes for an output stream: `1` for
   `ChildStdout` and `2` for `ChildStderr`. -}
export
outputStreamCode : OutputStream -> Int
outputStreamCode ChildStdout = 1
outputStreamCode ChildStderr = 2

{- | Reads up to `limit` bytes the child has written to `stream`, without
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
   ``` -}
export
tryRead : Process p ->
  OutputStream ->
  Int ->
  <Exec p> Result ProcessError (Option Bytes)
tryRead p stream limit =
  match processTryReadRaw p (outputStreamCode stream) limit
    Err e => Err (rawError e)
    Ok block => Ok (map adoptByteBlockUnsafe block)

{- | Writes `count` bytes of `bytes`, starting at `offset`, to the child's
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
   ``` -}
export
tryWrite : Process p ->
  Bytes ->
  Int ->
  Int ->
  <Exec p> Result ProcessError (Option Int)
tryWrite p bytes offset count =
  mapErr
    rawError
    (processTryWriteRaw p (lendByteBlockUnsafe bytes) offset count)

{- | The descriptor number of one of the child's pipes, for `async.waitRead`
   and `async.waitWrite`.

   `stream` is `0` for standard input, `1` for standard output and `2` for
   standard error. The number is only for waiting: reads and writes go
   through `tryRead` and `tryWrite`. -}
export
streamFd : Process p -> Int -> <Exec p> Result ProcessError Int
streamFd p stream = mapErr rawError (processStreamFdRaw p (pipeStream stream))

-- The primitive numbers the child's own descriptor 3. Here 3 names no pipe,
-- like every other number past 2, so it is asked for as one.
pipeStream : Int -> Int
pipeStream 3 = 4
pipeStream n = n

{- | The descriptor that reads as ready once the child has exited, for
   `async.waitRead`.

   The number is only for waiting: `pollExit` collects the exit, and after
   that there is no descriptor and the answer is an `Err`. -}
export
exitFd : Process p -> <Exec p> Result ProcessError Int
exitFd p = mapErr rawError (processStreamFdRaw p 3)

{- | The child's operating-system process id, as a process listing shows it.

   The answer is `Ok` while the child's exit has not been collected. Once
   `pollExit` has returned the exit, or `dispose` has run, it is an `Err`,
   because the number may by then name another process. -}
export
pid : Process p -> <Exec p> Result ProcessError Int
pid p = mapErr rawError (processPidRaw p)

-- # Running to the end

{- | What `run` is asked to do, read from `runOptions` and changed field by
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
   its first byte of output. -}
public export data RunOptions = RunOptions {
  arguments : List String,
  workDir : WorkDir,
  environment : List (String, String),
  input : Option Bytes,
  timeoutMs : Option Int,
  outputLimit : Option Int,
  mergeStderr : Bool,
} deriving (Eq, Debug)

{- | The options `run` starts from: no arguments, the working directory `/`,
   an empty environment, no input, no time limit, no output limit, and the
   child's two output streams kept apart.

   `inheritOptions ()` starts from the caller's own directory and environment
   instead.

   > runOptions.timeoutMs
   None
   > runOptions.outputLimit
   None
   > runOptions.arguments
   [] -}
export
runOptions : RunOptions
runOptions = RunOptions {
  arguments = [],
  workDir = rootDir,
  environment = [],
  input = None,
  timeoutMs = None,
  outputLimit = None,
  mergeStderr = False,
}

{- | `runOptions` with the working directory set to this program's current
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
   ``` -}
export
inheritOptions : Unit -> <Env> RunOptions
inheritOptions _ =
  { runOptions | workDir = ownDir (), environment = environment () }

{- | How a run ended, with the status the child ended with: `Ended` for a child
   that finished before the time limit, `TimedOut` for one that was still
   running when the limit passed and was then stopped, and `OutputLimited`
   for one stopped because an output stream passed `outputLimit`. The status
   of a stopped child is the signal that stopped it, or an exit code if it
   exited as the request arrived. -}
-- No constructor is a failure: each carries a finished run's status.
-- lint-disable-next-line rule-clone-type
public export data RunEnd =
  | Ended ExitStatus
  | TimedOut ExitStatus
  | OutputLimited ExitStatus
  deriving (Eq, Debug)

{- | What a run produced: how it ended, and what the child wrote to its
   standard output (`out`) and standard error (`err`). After a `TimedOut` the
   two hold what was written before the child's group was ended, and after an
   `OutputLimited` the first `outputLimit` bytes of each. -}
public export data RunResult text = RunResult {
  outcome : RunEnd,
  out : text,
  err : text,
} deriving (Eq, Debug)

-- What the loop knows between two looks at the child. `pending` is the input
-- still to be written, with the offset reached. `stopAt` is the moment the
-- limit passed; the child is asked to stop then and killed `graceSec` later.
-- `idle` counts the looks in a row that left nothing to watch but the exit.
-- `outLeft` and `errLeft` are the bytes each stream may still hand on,
-- `overflowed` whether one of them passed its limit, and `cutOff` whether
-- that is why the child was asked to stop.
data Watch = Watch {
  outChunks : List Bytes,
  errChunks : List Bytes,
  outOpen : Bool,
  errOpen : Bool,
  outLeft : Option Int,
  errLeft : Option Int,
  overflowed : Bool,
  cutOff : Bool,
  status : Option ExitStatus,
  pending : Option (Bytes, Int),
  stopAt : Option Float,
  killed : Bool,
  idle : Int,
}

-- The time between asking a child to stop and killing it.
graceSec : Float
graceSec = 0.2

-- The longest wait between two looks at a child. A child's exit is not a
-- readable event, so a wait on its pipes alone could miss it.
sliceMs : Int
sliceMs = 20

-- The chunks of one stream read before the loop looks at the clock again, so
-- a child that never stops writing cannot hide its deadline.
readRounds : Int
readRounds = 16

pipedOptions : RunOptions -> SpawnOptions
pipedOptions opts = SpawnOptions {
  arguments = opts.arguments,
  workDir = opts.workDir,
  environment = opts.environment,
  stdin = if isSome opts.input then Piped else Null,
  stdout = Piped,
  stderr = if opts.mergeStderr then ToStdout else Piped,
  group = OwnGroup,
}

-- The options of `runAttached`: every stream that is not given input is this
-- program's own, and the child stays in this program's group.
attachedOptions : RunOptions -> SpawnOptions
attachedOptions opts = SpawnOptions {
  arguments = opts.arguments,
  workDir = opts.workDir,
  environment = opts.environment,
  stdin = if isSome opts.input then Piped else Inherit,
  stdout = Inherit,
  stderr = if opts.mergeStderr then ToStdout else Inherit,
  group = SameGroup,
}

-- What becomes of a piece of output just read: `keep` puts it on the list a
-- run answers with, and `handOn` gives it to the caller and keeps nothing.
keep : OutputStream -> Bytes -> List Bytes -> List Bytes
keep _ bytes chunks = bytes :: chunks

handOn : (OutputStream -> Bytes -> <e> Unit) ->
  OutputStream ->
  Bytes ->
  List Bytes ->
  <e> List Bytes
handOn onOutput stream bytes chunks =
  onOutput stream bytes
  chunks

-- One stream's state as `drain` reads it: what was kept, whether the stream
-- is still open, the bytes it may still hand on, and whether it passed that.
data Drained = Drained {
  chunks : List Bytes,
  open : Bool,
  left : Option Int,
  over : Bool,
}

-- Reads what one stream holds now. Past the stream's limit, what is read is
-- dropped, so that the child is never left waiting on a full pipe.
drain : Process p ->
  (OutputStream -> Bytes -> List Bytes -> <e> List Bytes) ->
  OutputStream ->
  Drained ->
  <Exec p | e> Result ProcessError Drained
drain child sink stream d0 = go readRounds d0
  where
    go 0 d = Ok d
    go n d = match tryRead child stream 65536
      Err e => Err e
      Ok None => Ok d
      Ok (Some bytes) =>
        if B.isEmpty bytes then
          Ok ({ d | open = False })
        else
          go (n - 1) (taken sink stream bytes d)

-- `d` after a piece of output is read: the part within the limit is handed
-- to `sink`, and the rest marks the stream as over its limit.
taken : (OutputStream -> Bytes -> List Bytes -> <e> List Bytes) ->
  OutputStream ->
  Bytes ->
  Drained ->
  <e> Drained
taken sink stream bytes d = match d.left
  None => { d | chunks = sink stream bytes d.chunks }
  Some n =>
    let room = max 0 n
    if B.length bytes <= room then
      { d |
        chunks = sink stream bytes d.chunks,
        left = Some (room - B.length bytes),
      }
    else
      let kept = B.sliceClamped 0 room bytes
      let chunks =
        if B.isEmpty kept then d.chunks else sink stream kept d.chunks
      { d | chunks = chunks, left = Some 0, over = True }

pump : Process p ->
  (OutputStream -> Bytes -> List Bytes -> <e> List Bytes) ->
  Watch ->
  <Exec p | e> Result ProcessError Watch
pump child sink w = do
  w1 <- pumpOut child sink w
  pumpErr child sink w1

pumpOut : Process p ->
  (OutputStream -> Bytes -> List Bytes -> <e> List Bytes) ->
  Watch ->
  <Exec p | e> Result ProcessError Watch
pumpOut child sink w =
  if w.outOpen then
    map
      (d => { w |
        outChunks = d.chunks,
        outOpen = d.open,
        outLeft = d.left,
        overflowed = w.overflowed || d.over,
      })
      (drain child sink ChildStdout Drained {
        chunks = w.outChunks,
        open = True,
        left = w.outLeft,
        over = False,
      })
  else
    Ok w

pumpErr : Process p ->
  (OutputStream -> Bytes -> List Bytes -> <e> List Bytes) ->
  Watch ->
  <Exec p | e> Result ProcessError Watch
pumpErr child sink w =
  if w.errOpen then
    map
      (d => { w |
        errChunks = d.chunks,
        errOpen = d.open,
        errLeft = d.left,
        overflowed = w.overflowed || d.over,
      })
      (drain child sink ChildStderr Drained {
        chunks = w.errChunks,
        open = True,
        left = w.errLeft,
        over = False,
      })
  else
    Ok w

-- Writes the next piece of the input, and closes the child's standard input
-- once all of it is written. A child that has closed its end gives up the
-- rest of the input without making the run fail.
feed : Process p -> Watch -> <Exec p> Result ProcessError Watch
feed child w = match w.pending
  None => Ok w
  Some (bytes, offset) =>
    if isSome w.status || offset >= B.length bytes then
      endInput child w
    else match tryWrite child bytes offset (min 65536 (B.length bytes - offset))
      Ok (Some n) => Ok ({ w | pending = Some (bytes, offset + n) })
      Ok None => Ok w
      Err (StreamFailed Write _) => endInput child w
      Err e => Err e

endInput : Process p -> Watch -> <Exec p> Result ProcessError Watch
endInput child w = map (_ => { w | pending = None }) (closeStdin child)

reap : Process p -> Watch -> <Exec p> Result ProcessError Watch
reap child w = match w.status
  Some _ => Ok w
  None => map (status => { w | status = status }) (pollExit child)

-- Asks the child to stop when the time limit has passed or an output stream
-- has passed its limit, and kills it when it has not stopped `graceSec`
-- later. A child that has already been collected has nothing to receive
-- either signal.
enforce : Process p -> Option Float -> Float -> Watch -> <Exec p> Watch
enforce child limit now w = match (w.stopAt, limit)
  (None, _) =>
    if w.overflowed || pastDeadline limit now then
      if isNone w.status then
        bestEffort
          "a child that just exited has nothing to stop"
          (signal child Terminate)
      { w | stopAt = Some now, cutOff = w.overflowed }
    else
      w
  (Some t, _) =>
    if not w.killed && isNone w.status && now >= t + graceSec then
      bestEffort
        "a child that just exited has nothing to kill"
        (signal child Kill)
      { w | killed = True }
    else
      w

pastDeadline : Option Float -> Float -> Bool
pastDeadline (Some deadline) now = now >= deadline
pastDeadline None _ = False

-- The child's status, once the loop has what it came for: the exit and the
-- end of both streams, or, after the limit, the exit and the grace period.
finished : Float -> Watch -> Option ExitStatus
finished now w =
  if not w.outOpen && not w.errOpen || graceOver now w then w.status else None

graceOver : Float -> Watch -> Bool
graceOver now w = match w.stopAt
  Some t => now >= t + graceSec
  None => False

-- Milliseconds until the loop must act on the clock, if it must.
untilClock : Option Float -> Float -> Watch -> Option Int
untilClock limit now w = match (w.stopAt, limit)
  (None, Some deadline) => Some (ceilMs (deadline - now))
  (Some t, _) => if w.killed then None else Some (ceilMs (t + graceSec - now))
  _ => None

-- `nap` cuts every wait to `sliceMs` and looks at the clock again, so a span
-- longer than a day is answered with a day: the product of a limit near the
-- end of `Int` would not fit.
ceilMs : Float -> Int
ceilMs sec = floatToInt (min 86400000.0 (sec * 1000.0)) + 1

-- The descriptors the loop has a reason to wake for, with what it wants of
-- each: bit 1 readable, bit 2 writable. The child's own descriptor reads as
-- ready when it exits, and is watched until the exit is collected.
interests : (Int, Int, Int, Int) -> Watch -> List (Int, Int)
interests (fin, fout, ferr, fexit) w =
  (if w.outOpen then [(fout, 1)] else [])
    ++ (if w.errOpen then [(ferr, 1)] else [])
    ++ (if isSome w.pending then [(fin, 2)] else [])
    ++ (if isNone w.status && fexit >= 0 then [(fexit, 1)] else [])

-- Waits until a watched descriptor is ready or the next look is due, and
-- answers the watch for the next look. With nothing to watch, only the
-- child's exit is left to notice, and the wait is `idleMs`.
nap : (Int, Int, Int, Int) -> Option Float -> Float -> Watch -> <Clock> Watch
nap fds limit now w =
  let due = match untilClock limit now w
    Some ms => max 1 (min sliceMs ms)
    None => sliceMs
  match interests fds w
    [] =>
      sleepMs (idleMs w.idle due)
      { w | idle = w.idle + 1 }
    wanted =>
      let fdArray = arrayFromList (map fst wanted)
      let wantArray = arrayFromList (map snd wanted)
      match ioPoll fdArray wantArray due
        Ok _ => { w | idle = 0 }
        Err _ =>
          sleepMs 1
          { w | idle = 0 }

-- The sleep before look number `idle` of a run of looks with nothing to
-- watch, when the next look is due in `due` milliseconds. A child's pipes
-- close a moment before its exit can be collected, so the first looks follow
-- at once; a child that closed its streams and runs on is looked at ever
-- more rarely.
idleMs : Int -> Int -> Int
idleMs idle due
  | idle < 40 = 0
  | idle < 60 = 1
  | otherwise = min due 5

-- One look at the child: what it wrote, what is left to send it, whether it
-- has exited.
look : Process p ->
  (OutputStream -> Bytes -> List Bytes -> <e> List Bytes) ->
  Watch ->
  <Exec p | e> Result ProcessError Watch
look child sink w = do
  w1 <- pump child sink w
  w2 <- feed child w1
  reap child w2

supervise : Process p ->
  (OutputStream -> Bytes -> List Bytes -> <e> List Bytes) ->
  (Int, Int, Int, Int) ->
  Option Float ->
  Watch ->
  <Exec p, Clock | e> Result ProcessError (ExitStatus, Watch)
supervise child sink fds limit w0 = go w0
  where
    go w = match look child sink w
      Err e => Err e
      Ok w1 =>
        let now = monotonicSec ()
        match finished now w1
          Some status => Ok (status, w1)
          None => go (nap fds limit now (enforce child limit now w1))

-- Waits for a killed child's exit, so that its handle can be released.
awaitExit : Process p -> Int -> <Exec p, Clock> Unit
awaitExit _ 0 = ()
awaitExit child n = match pollExit child
  Ok None =>
    sleepMs 2
    awaitExit child (n - 1)
  _ => ()

-- Ends a child that the run cannot finish with, and releases its handle.
abandon : Process p -> <Exec p, Clock> Unit
abandon child =
  bestEffort
    "a child that already exited has nothing to kill"
    (signal child Kill)
  awaitExit child 500
  bestEffort "the handle is released when the child has exited" (dispose child)

-- Settles a launch that `start` left unfinished.
cancelLaunch : LaunchTicket p -> Int -> <Exec p, Clock> Unit
cancelLaunch _ 0 = ()
cancelLaunch ticket n = match abortStart ticket
  Ok LaunchPending =>
    sleepMs 1
    cancelLaunch ticket (n - 1)
  Ok (LaunchStarted child) => abandon child
  _ => ()

watchOf : SpawnOptions -> Option Bytes -> Option Int -> Watch
watchOf spawn input outputLimit = Watch {
  outChunks = [],
  errChunks = [],
  outOpen = spawn.stdout == Piped,
  errOpen = spawn.stderr == Piped,
  outLeft = outputLimit,
  errLeft = outputLimit,
  overflowed = False,
  cutOff = False,
  status = None,
  pending = map (bytes => (bytes, 0)) input,
  stopAt = None,
  killed = False,
  idle = 0,
}

-- The run of a child that has started, up to but not including its release:
-- how it ended, and the watch that holds what `sink` kept.
drive : Process p ->
  SpawnOptions ->
  RunOptions ->
  (OutputStream -> Bytes -> List Bytes -> <e> List Bytes) ->
  <Exec p, Clock | e> Result ProcessError (RunEnd, Watch)
drive child spawn opts sink =
  let t0 = monotonicSec ()
  let limit = map (ms => t0 + intToFloat ms / 1000.0) opts.timeoutMs
  do
    fds <- streamFds child spawn
    ended <- supervise
      child
      sink
      fds
      limit
      (watchOf spawn opts.input opts.outputLimit)
    let (status, w) = ended
    Ok (runEnd status w, w)

-- How the run ended, by what asked the child to stop, if anything did.
runEnd : ExitStatus -> Watch -> RunEnd
runEnd status w
  | w.cutOff = OutputLimited status
  | isSome w.stopAt = TimedOut status
  | otherwise = Ended status

-- Starts `program`, drives it to its end and releases it, whatever happens.
runWith : (program : String) ->
  SpawnOptions ->
  RunOptions ->
  (OutputStream -> Bytes -> List Bytes -> <e> List Bytes) ->
  <Exec program, Clock | e> Result ProcessError (RunEnd, Watch)
runWith program spawn opts sink = match launch nameOrAbsolute program spawn
  Err (StartRejected e) => Err e
  Err (StartCleanupPending e ticket) =>
    cancelLaunch ticket 1000
    Err e
  Ok child => match drive child spawn opts sink
    Err e =>
      abandon child
      Err e
    Ok result => map (_ => result) (dispose child)

-- The descriptors of the child's standard input, output and error, and its
-- own. A stream that is not piped has none, and the child has none when it
-- can only be asked whether it has exited.
streamFds : Process p ->
  SpawnOptions ->
  <Exec p> Result ProcessError (Int, Int, Int, Int)
streamFds child spawn = do
  fin <- pipedFd child spawn.stdin 0
  fout <- pipedFd child spawn.stdout 1
  ferr <- pipedFd child spawn.stderr 2
  Ok (fin, fout, ferr, resultOr (0 - 1) (exitFd child))

pipedFd : Process p -> PipeChoice -> Int -> <Exec p> Result ProcessError Int
pipedFd child Piped stream = streamFd child stream
pipedFd _ _ _ = Ok (0 - 1)

{- | Runs `program` to its end and answers how it ended with the bytes it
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
   ``` -}
export
runBytes : (program : String) ->
  RunOptions ->
  <Exec program, Clock> Result ProcessError (RunResult Bytes)
runBytes program opts =
  map
    ((outcome, w) => RunResult {
      outcome = outcome,
      out = B.concat (reverse w.outChunks),
      err = B.concat (reverse w.errChunks),
    })
    (runWith program (pipedOptions opts) opts keep)

{- | Runs `program` to its end as `run` does, and hands each piece of its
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
   ``` -}
export
runStreaming : (program : String) ->
  RunOptions ->
  (OutputStream -> Bytes -> <e> Unit) ->
  <Exec program, Clock | e> Result ProcessError RunEnd
runStreaming program opts onOutput =
  map fst (runWith program (pipedOptions opts) opts (handOn onOutput))

{- | Runs `program` to its end and answers how it ended, with what it wrote to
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
   ``` -}
export
run : (program : String) ->
  RunOptions ->
  <Exec program, Clock> Result ProcessError (RunResult String)
run program opts =
  map
    (r => RunResult {
      outcome = r.outcome,
      out = B.decodeUtf8Lossy r.out,
      err = B.decodeUtf8Lossy r.err,
    })
    (runBytes program opts)

{- | Runs `program` to its end on this program's own streams, as a shell runs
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
   ``` -}
export
runAttached : (program : String) ->
  RunOptions ->
  <Exec program, Clock> Result ProcessError RunEnd
runAttached program opts =
  if isSome opts.outputLimit then
    Err
      (InvalidSpawn
        "runAttached reads no output, so it takes no outputLimit; use run or runStreaming")
  else
    map fst (runWith program (attachedOptions opts) opts keep)

import test.{expectTrue}

test "launch progress decodes pending, failed, and aborted shapes" =
  let pending = progressResult (Ok (0, None, None))
  let failed = progressResult (Ok (2, None, Some (12, 0, "cancelled")))
  let aborted = progressResult (Ok (3, None, None))
  expectTrue (match (pending, failed, aborted)
    (Ok LaunchPending, Ok (LaunchFailed LaunchCancelled), Ok LaunchAborted) =>
      True
    _ => False)

test "stream errors preserve operation and busy state" = expectTrue (match (
  rawError (13, 0, "bad"),
  rawError (14, 5, "read"),
  rawError (15, 32, "write"),
  rawError (17, 0, "busy"),
)
  (InvalidIO "bad", StreamFailed Read readError, StreamFailed Write writeError, ProcessBusy) =>
    (readError.code, writeError.code) == ("EIO", "EPIPE")
  _ => False)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("io_error") ((mem "IoError" true) (mem "fromHostText" false) (mem "kindOf" false))))
(DUse false (UseAlias ("io_error") "IoError"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "PipeChoice" () ((variant "Piped" (ConPos)) (variant "Null" (ConPos)) (variant "Inherit" (ConPos)) (variant "ToStdout" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PipeChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Piped") (PCon "Piped")) () (EVar "True")) (arm (PTuple (PCon "Null") (PCon "Null")) () (EVar "True")) (arm (PTuple (PCon "Inherit") (PCon "Inherit")) () (EVar "True")) (arm (PTuple (PCon "ToStdout") (PCon "ToStdout")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PipeChoice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Piped") () (ELit (LString "Piped"))) (arm (PCon "Null") () (ELit (LString "Null"))) (arm (PCon "Inherit") () (ELit (LString "Inherit"))) (arm (PCon "ToStdout") () (ELit (LString "ToStdout")))))))
(DData Public "GroupChoice" () ((variant "SameGroup" (ConPos)) (variant "OwnGroup" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GroupChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SameGroup") (PCon "SameGroup")) () (EVar "True")) (arm (PTuple (PCon "OwnGroup") (PCon "OwnGroup")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "GroupChoice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SameGroup") () (ELit (LString "SameGroup"))) (arm (PCon "OwnGroup") () (ELit (LString "OwnGroup")))))))
(DData Public "ProcessSignal" () ((variant "Terminate" (ConPos)) (variant "Kill" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessSignal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Terminate") (PCon "Terminate")) () (EVar "True")) (arm (PTuple (PCon "Kill") (PCon "Kill")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessSignal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Terminate") () (ELit (LString "Terminate"))) (arm (PCon "Kill") () (ELit (LString "Kill")))))))
(DData Abstract "WorkDir" () ((variant "WorkDir" (ConPos (TyCon "String"))) (variant "OwnDir" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "WorkDir")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "WorkDir" (PVar "$der$a0")) (PCon "WorkDir" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnDir" (PVar "$der$a0")) (PCon "OwnDir" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WorkDir")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "WorkDir" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WorkDir ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnDir" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnDir ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "rootDir" (TyCon "WorkDir"))
(DFunDef false "rootDir" () (EApp (EVar "WorkDir") (ELit (LString "/"))))
(DTypeSig true "ownDir" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "WorkDir"))))
(DFunDef false "ownDir" (PWild) (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "OwnDir") (EVar "dir"))) (arm (PCon "Err" PWild) () (EVar "rootDir"))))
(DTypeSig true "workDirAt" (TyFun (TyNamed "dir" (TyCon "String")) (TyEffect ((atom "FileRead" (name "dir"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "WorkDir")))))
(DFunDef false "workDirAt" ((PVar "dir")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "stringStartsWith") (ELit (LString "/"))) (EVar "dir"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "IoError.newAt") (EVar "dir")) (EVar "IoError.InvalidInput")) (ELit (LString "a working directory is an absolute path")))) (EMatch (EApp (EVar "statFile") (EVar "dir")) (arm (PCon "Ok" (PTuple PWild (PCon "True") PWild PWild)) () (EMatch (EApp (EVar "canonicalizePath") (EVar "dir")) (arm (PCon "Ok" (PVar "resolved")) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "resolved") (EVar "dir")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "�"))) (EVar "resolved")))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "IoError.newAt") (EVar "dir")) (EVar "IoError.InvalidData")) (ELit (LString "the path it resolves to holds a byte that is not valid UTF-8, or U+FFFD, and is not the path as written")))) (EApp (EVar "Ok") (EApp (EVar "WorkDir") (EVar "resolved"))))) (arm (PCon "Err" (PVar "host")) () (EApp (EVar "Err") (EApp (EApp (EVar "IoError.fromHostTextAt") (EVar "dir")) (EVar "host")))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "IoError.newAt") (EVar "dir")) (EVar "IoError.NotADirectory")) (ELit (LString "not a directory"))))) (arm (PCon "Err" (PVar "host")) () (EApp (EVar "Err") (EApp (EApp (EVar "IoError.fromHostTextAt") (EVar "dir")) (EVar "host")))))))
(DTypeSig true "workDirPath" (TyFun (TyCon "WorkDir") (TyCon "String")))
(DFunDef false "workDirPath" ((PCon "WorkDir" (PVar "dir"))) (EVar "dir"))
(DFunDef false "workDirPath" ((PCon "OwnDir" (PVar "dir"))) (EVar "dir"))
(DTypeSig false "launchDir" (TyFun (TyCon "WorkDir") (TyCon "String")))
(DFunDef false "launchDir" ((PCon "WorkDir" (PVar "dir"))) (EVar "dir"))
(DFunDef false "launchDir" ((PCon "OwnDir" PWild)) (ELit (LString ".")))
(DData Public "SpawnOptions" () ((variant "SpawnOptions" (ConNamed (field "arguments" (TyApp (TyCon "List") (TyCon "String"))) (field "workDir" (TyCon "WorkDir")) (field "environment" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "stdin" (TyCon "PipeChoice")) (field "stdout" (TyCon "PipeChoice")) (field "stderr" (TyCon "PipeChoice")) (field "group" (TyCon "GroupChoice"))))) ())
(DImpl true "Eq" ((TyCon "SpawnOptions")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SpawnOptions" ((rf "arguments" (PVar "$der$a0")) (rf "workDir" (PVar "$der$a1")) (rf "environment" (PVar "$der$a2")) (rf "stdin" (PVar "$der$a3")) (rf "stdout" (PVar "$der$a4")) (rf "stderr" (PVar "$der$a5")) (rf "group" (PVar "$der$a6"))) false) (PRec "SpawnOptions" ((rf "arguments" (PVar "$der$b0")) (rf "workDir" (PVar "$der$b1")) (rf "environment" (PVar "$der$b2")) (rf "stdin" (PVar "$der$b3")) (rf "stdout" (PVar "$der$b4")) (rf "stderr" (PVar "$der$b5")) (rf "group" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "SpawnOptions")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SpawnOptions" ((rf "arguments" (PVar "$der$a0")) (rf "workDir" (PVar "$der$a1")) (rf "environment" (PVar "$der$a2")) (rf "stdin" (PVar "$der$a3")) (rf "stdout" (PVar "$der$a4")) (rf "stderr" (PVar "$der$a5")) (rf "group" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SpawnOptions {")) (ELit (LString " arguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", workDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", environment = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", stdin = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", stdout = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", stderr = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", group = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DTypeSig true "spawnOptions" (TyCon "SpawnOptions"))
(DFunDef false "spawnOptions" () (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit)) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Inherit")) (fa "stdout" (EVar "Inherit")) (fa "stderr" (EVar "Inherit")) (fa "group" (EVar "SameGroup")))))
(DData Public "ProcessOperation" () ((variant "Validate" (ConPos)) (variant "Pipe" (ConPos)) (variant "Fork" (ConPos)) (variant "Chdir" (ConPos)) (variant "ExecImage" (ConPos)) (variant "Wait" (ConPos)) (variant "Close" (ConPos)) (variant "LaunchHandshake" (ConPos)) (variant "Read" (ConPos)) (variant "Write" (ConPos)) (variant "StreamLookup" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessOperation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Validate") (PCon "Validate")) () (EVar "True")) (arm (PTuple (PCon "Pipe") (PCon "Pipe")) () (EVar "True")) (arm (PTuple (PCon "Fork") (PCon "Fork")) () (EVar "True")) (arm (PTuple (PCon "Chdir") (PCon "Chdir")) () (EVar "True")) (arm (PTuple (PCon "ExecImage") (PCon "ExecImage")) () (EVar "True")) (arm (PTuple (PCon "Wait") (PCon "Wait")) () (EVar "True")) (arm (PTuple (PCon "Close") (PCon "Close")) () (EVar "True")) (arm (PTuple (PCon "LaunchHandshake") (PCon "LaunchHandshake")) () (EVar "True")) (arm (PTuple (PCon "Read") (PCon "Read")) () (EVar "True")) (arm (PTuple (PCon "Write") (PCon "Write")) () (EVar "True")) (arm (PTuple (PCon "StreamLookup") (PCon "StreamLookup")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessOperation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Validate") () (ELit (LString "Validate"))) (arm (PCon "Pipe") () (ELit (LString "Pipe"))) (arm (PCon "Fork") () (ELit (LString "Fork"))) (arm (PCon "Chdir") () (ELit (LString "Chdir"))) (arm (PCon "ExecImage") () (ELit (LString "ExecImage"))) (arm (PCon "Wait") () (ELit (LString "Wait"))) (arm (PCon "Close") () (ELit (LString "Close"))) (arm (PCon "LaunchHandshake") () (ELit (LString "LaunchHandshake"))) (arm (PCon "Read") () (ELit (LString "Read"))) (arm (PCon "Write") () (ELit (LString "Write"))) (arm (PCon "StreamLookup") () (ELit (LString "StreamLookup")))))))
(DData Public "ProcessError" () ((variant "InvalidSpawn" (ConPos (TyCon "String"))) (variant "SpawnFailed" (ConPos (TyCon "ProcessOperation") (TyCon "IoError"))) (variant "ProcessClosed" (ConPos)) (variant "StillRunning" (ConPos)) (variant "WaitFailed" (ConPos (TyCon "IoError"))) (variant "CloseFailed" (ConPos (TyCon "IoError"))) (variant "Unsupported" (ConPos (TyCon "String"))) (variant "LaunchCancelled" (ConPos)) (variant "InvalidIO" (ConPos (TyCon "String"))) (variant "StreamFailed" (ConPos (TyCon "ProcessOperation") (TyCon "IoError"))) (variant "SubmissionQueueFull" (ConPos)) (variant "ProcessBusy" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InvalidSpawn" (PVar "$der$a0")) (PCon "InvalidSpawn" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SpawnFailed" (PVar "$der$a0") (PVar "$der$a1")) (PCon "SpawnFailed" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ProcessClosed") (PCon "ProcessClosed")) () (EVar "True")) (arm (PTuple (PCon "StillRunning") (PCon "StillRunning")) () (EVar "True")) (arm (PTuple (PCon "WaitFailed" (PVar "$der$a0")) (PCon "WaitFailed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CloseFailed" (PVar "$der$a0")) (PCon "CloseFailed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unsupported" (PVar "$der$a0")) (PCon "Unsupported" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LaunchCancelled") (PCon "LaunchCancelled")) () (EVar "True")) (arm (PTuple (PCon "InvalidIO" (PVar "$der$a0")) (PCon "InvalidIO" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "StreamFailed" (PVar "$der$a0") (PVar "$der$a1")) (PCon "StreamFailed" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "SubmissionQueueFull") (PCon "SubmissionQueueFull")) () (EVar "True")) (arm (PTuple (PCon "ProcessBusy") (PCon "ProcessBusy")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "InvalidSpawn" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidSpawn ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SpawnFailed" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SpawnFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ProcessClosed") () (ELit (LString "ProcessClosed"))) (arm (PCon "StillRunning") () (ELit (LString "StillRunning"))) (arm (PCon "WaitFailed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WaitFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CloseFailed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CloseFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Unsupported" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Unsupported ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LaunchCancelled") () (ELit (LString "LaunchCancelled"))) (arm (PCon "InvalidIO" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidIO ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "StreamFailed" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "StreamFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "SubmissionQueueFull") () (ELit (LString "SubmissionQueueFull"))) (arm (PCon "ProcessBusy") () (ELit (LString "ProcessBusy")))))))
(DData Public "OutputStream" () ((variant "ChildStdout" (ConPos)) (variant "ChildStderr" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OutputStream")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ChildStdout") (PCon "ChildStdout")) () (EVar "True")) (arm (PTuple (PCon "ChildStderr") (PCon "ChildStderr")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OutputStream")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ChildStdout") () (ELit (LString "ChildStdout"))) (arm (PCon "ChildStderr") () (ELit (LString "ChildStderr")))))))
(DData Public "ExitStatus" () ((variant "Exited" (ConPos (TyCon "Int"))) (variant "Signalled" (ConPos (TyCon "Int") (TyCon "Bool")))) ())
(DImpl true "Eq" ((TyCon "ExitStatus")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Exited" (PVar "$der$a0")) (PCon "Exited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Signalled" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Signalled" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ExitStatus")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Exited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Exited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Signalled" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Signalled ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "StartError" ("ticket") ((variant "StartRejected" (ConPos (TyCon "ProcessError"))) (variant "StartCleanupPending" (ConPos (TyCon "ProcessError") (TyVar "ticket")))) ())
(DData Public "LaunchProgress" ("process") ((variant "LaunchPending" (ConPos)) (variant "LaunchStarted" (ConPos (TyVar "process"))) (variant "LaunchFailed" (ConPos (TyCon "ProcessError"))) (variant "LaunchAborted" (ConPos))) ())
(DImpl true "Debug" ((TyApp (TyCon "StartError") (TyVar "ticket"))) () ((im "debug" ((PCon "StartRejected" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "StartRejected ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDisplayWrap") (EApp (EVar "debug") (EVar "e"))))) (ELit (LString "")))) (im "debug" ((PCon "StartCleanupPending" (PVar "e") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "StartCleanupPending ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDisplayWrap") (EApp (EVar "debug") (EVar "e"))))) (ELit (LString " <ticket>"))))))
(DImpl true "Debug" ((TyApp (TyCon "LaunchProgress") (TyVar "process"))) () ((im "debug" ((PCon "LaunchPending")) (ELit (LString "LaunchPending"))) (im "debug" ((PCon "LaunchStarted" PWild)) (ELit (LString "LaunchStarted <process>"))) (im "debug" ((PCon "LaunchFailed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "LaunchFailed ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDisplayWrap") (EApp (EVar "debug") (EVar "e"))))) (ELit (LString "")))) (im "debug" ((PCon "LaunchAborted")) (ELit (LString "LaunchAborted")))))
(DImpl true "Display" ((TyCon "ProcessError")) () ((im "display" ((PCon "InvalidSpawn" (PVar "why"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the process options were refused: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (im "display" ((PCon "SpawnFailed" (PVar "op") (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not start the program: ")) (EApp (EVar "$core.display") (EApp (EVar "stepText") (EVar "op")))) (ELit (LString " failed: "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))) (im "display" ((PCon "ProcessClosed")) (ELit (LString "the process handle is closed"))) (im "display" ((PCon "StillRunning")) (ELit (LString "the process is still running"))) (im "display" ((PCon "WaitFailed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "could not collect the exit status: ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))) (im "display" ((PCon "CloseFailed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "could not close a process stream: ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))) (im "display" ((PCon "Unsupported" (PVar "why"))) (EBinOp "++" (EBinOp "++" (ELit (LString "child processes are not supported here: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (im "display" ((PCon "LaunchCancelled")) (ELit (LString "the launch was cancelled"))) (im "display" ((PCon "InvalidIO" (PVar "why"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a process stream request was out of range: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (im "display" ((PCon "StreamFailed" (PVar "op") (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "stepText") (EVar "op")))) (ELit (LString " on a process stream failed: "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))) (im "display" ((PCon "SubmissionQueueFull")) (ELit (LString "too many launches are pending"))) (im "display" ((PCon "ProcessBusy")) (ELit (LString "another operation on this process is in progress")))))
(DImpl true "Display" ((TyApp (TyCon "StartError") (TyVar "ticket"))) () ((im "display" ((PCon "StartRejected" (PVar "e"))) (EApp (EVar "display") (EVar "e"))) (im "display" ((PCon "StartCleanupPending" (PVar "e") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "; a child may still exist until the launch is settled with retryStart, checkStart or abortStart"))))))
(DTypeSig false "stepText" (TyFun (TyCon "ProcessOperation") (TyCon "String")))
(DFunDef false "stepText" ((PCon "Validate")) (ELit (LString "checking the program and options")))
(DFunDef false "stepText" ((PCon "Pipe")) (ELit (LString "connecting its streams")))
(DFunDef false "stepText" ((PCon "Fork")) (ELit (LString "creating the child")))
(DFunDef false "stepText" ((PCon "Chdir")) (ELit (LString "entering its working directory")))
(DFunDef false "stepText" ((PCon "ExecImage")) (ELit (LString "running it")))
(DFunDef false "stepText" ((PCon "Wait")) (ELit (LString "waiting for it")))
(DFunDef false "stepText" ((PCon "Close")) (ELit (LString "closing a stream")))
(DFunDef false "stepText" ((PCon "LaunchHandshake")) (ELit (LString "reading its launch report")))
(DFunDef false "stepText" ((PCon "Read")) (ELit (LString "reading")))
(DFunDef false "stepText" ((PCon "Write")) (ELit (LString "writing")))
(DFunDef false "stepText" ((PCon "StreamLookup")) (ELit (LString "finding a stream")))
(DTypeSig false "hostError" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "hostError" ((PVar "number") (PVar "step")) (EBlock (DoLet false false (PVar "code") (EApp (EVar "errnoCode") (EVar "number"))) (DoExpr (ERecordCreate "IoError" ((fa "kind" (EApp (EVar "kindOf") (EVar "code"))) (fa "code" (EVar "code")) (fa "subject" (EVar "None")) (fa "message" (EApp (EApp (EVar "hostMessage") (EVar "number")) (EVar "step"))))))))
(DTypeSig false "hostMessage" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "hostMessage" ((PLit (LInt 0)) (PVar "step")) (EVar "step"))
(DFunDef false "hostMessage" (PWild (PLit (LString "interpreter missing"))) (ELit (LString "the file exists; the interpreter its #! line names was not found")))
(DFunDef false "hostMessage" ((PLit (LInt 13)) (PVar "step")) (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "permission denied: "))) (EVar "step")) (EVar "step") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "hostMessage" ((PVar "number") PWild) (EApp (EVar "errnoText") (EVar "number")))
(DTypeSig false "errnoCode" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "errnoCode" ((PLit (LInt 1))) (ELit (LString "EPERM")))
(DFunDef false "errnoCode" ((PLit (LInt 2))) (ELit (LString "ENOENT")))
(DFunDef false "errnoCode" ((PLit (LInt 4))) (ELit (LString "EINTR")))
(DFunDef false "errnoCode" ((PLit (LInt 5))) (ELit (LString "EIO")))
(DFunDef false "errnoCode" ((PLit (LInt 7))) (ELit (LString "E2BIG")))
(DFunDef false "errnoCode" ((PLit (LInt 8))) (ELit (LString "ENOEXEC")))
(DFunDef false "errnoCode" ((PLit (LInt 9))) (ELit (LString "EBADF")))
(DFunDef false "errnoCode" ((PLit (LInt 10))) (ELit (LString "ECHILD")))
(DFunDef false "errnoCode" ((PLit (LInt 11))) (ELit (LString "EAGAIN")))
(DFunDef false "errnoCode" ((PLit (LInt 12))) (ELit (LString "ENOMEM")))
(DFunDef false "errnoCode" ((PLit (LInt 13))) (ELit (LString "EACCES")))
(DFunDef false "errnoCode" ((PLit (LInt 20))) (ELit (LString "ENOTDIR")))
(DFunDef false "errnoCode" ((PLit (LInt 21))) (ELit (LString "EISDIR")))
(DFunDef false "errnoCode" ((PLit (LInt 22))) (ELit (LString "EINVAL")))
(DFunDef false "errnoCode" ((PLit (LInt 23))) (ELit (LString "ENFILE")))
(DFunDef false "errnoCode" ((PLit (LInt 24))) (ELit (LString "EMFILE")))
(DFunDef false "errnoCode" ((PLit (LInt 26))) (ELit (LString "ETXTBSY")))
(DFunDef false "errnoCode" ((PLit (LInt 32))) (ELit (LString "EPIPE")))
(DFunDef false "errnoCode" ((PLit (LInt 36))) (ELit (LString "ENAMETOOLONG")))
(DFunDef false "errnoCode" ((PLit (LInt 40))) (ELit (LString "ELOOP")))
(DFunDef false "errnoCode" (PWild) (ELit (LString "EUNKNOWN")))
(DTypeSig false "errnoText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "errnoText" ((PLit (LInt 1))) (ELit (LString "operation not permitted")))
(DFunDef false "errnoText" ((PLit (LInt 2))) (ELit (LString "no such file or directory")))
(DFunDef false "errnoText" ((PLit (LInt 4))) (ELit (LString "interrupted")))
(DFunDef false "errnoText" ((PLit (LInt 5))) (ELit (LString "input/output error")))
(DFunDef false "errnoText" ((PLit (LInt 7))) (ELit (LString "argument list too long")))
(DFunDef false "errnoText" ((PLit (LInt 8))) (ELit (LString "not an executable format")))
(DFunDef false "errnoText" ((PLit (LInt 9))) (ELit (LString "bad file descriptor")))
(DFunDef false "errnoText" ((PLit (LInt 10))) (ELit (LString "no child processes")))
(DFunDef false "errnoText" ((PLit (LInt 11))) (ELit (LString "resource temporarily unavailable")))
(DFunDef false "errnoText" ((PLit (LInt 12))) (ELit (LString "out of memory")))
(DFunDef false "errnoText" ((PLit (LInt 13))) (ELit (LString "permission denied")))
(DFunDef false "errnoText" ((PLit (LInt 20))) (ELit (LString "not a directory")))
(DFunDef false "errnoText" ((PLit (LInt 21))) (ELit (LString "is a directory")))
(DFunDef false "errnoText" ((PLit (LInt 22))) (ELit (LString "invalid argument")))
(DFunDef false "errnoText" ((PLit (LInt 23))) (ELit (LString "too many open files in the system")))
(DFunDef false "errnoText" ((PLit (LInt 24))) (ELit (LString "too many open files")))
(DFunDef false "errnoText" ((PLit (LInt 26))) (ELit (LString "text file busy")))
(DFunDef false "errnoText" ((PLit (LInt 32))) (ELit (LString "broken pipe")))
(DFunDef false "errnoText" ((PLit (LInt 36))) (ELit (LString "file name too long")))
(DFunDef false "errnoText" ((PLit (LInt 40))) (ELit (LString "too many levels of symbolic links")))
(DFunDef false "errnoText" ((PVar "number")) (EBinOp "++" (EBinOp "++" (ELit (LString "host error ")) (EApp (EVar "$core.display") (EVar "number"))) (ELit (LString ""))))
(DTypeSig false "choice" (TyFun (TyCon "PipeChoice") (TyCon "Int")))
(DFunDef false "choice" ((PCon "Piped")) (ELit (LInt 0)))
(DFunDef false "choice" ((PCon "Null")) (ELit (LInt 1)))
(DFunDef false "choice" ((PCon "Inherit")) (ELit (LInt 2)))
(DFunDef false "choice" ((PCon "ToStdout")) (ELit (LInt 3)))
(DTypeSig false "groupCode" (TyFun (TyCon "GroupChoice") (TyCon "Int")))
(DFunDef false "groupCode" ((PCon "SameGroup")) (ELit (LInt 0)))
(DFunDef false "groupCode" ((PCon "OwnGroup")) (ELit (LInt 1)))
(DTypeSig false "signalCode" (TyFun (TyCon "ProcessSignal") (TyCon "Int")))
(DFunDef false "signalCode" ((PCon "Terminate")) (ELit (LInt 0)))
(DFunDef false "signalCode" ((PCon "Kill")) (ELit (LInt 1)))
(DTypeSig false "rawError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "ProcessError")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 0)) PWild (PVar "msg"))) (EApp (EVar "InvalidSpawn") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 1)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Pipe")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 2)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Fork")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 3)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Chdir")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 4)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "ExecImage")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 5)) (PVar "e") (PVar "msg"))) (EApp (EVar "WaitFailed") (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 6)) (PVar "e") (PVar "msg"))) (EApp (EVar "CloseFailed") (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 7)) PWild (PVar "msg"))) (EApp (EVar "Unsupported") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 8)) PWild PWild)) (EVar "ProcessClosed"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 9)) PWild PWild)) (EVar "StillRunning"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 10)) PWild (PVar "msg"))) (EApp (EVar "Unsupported") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 11)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "LaunchHandshake")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 12)) PWild PWild)) (EVar "LaunchCancelled"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 13)) PWild (PVar "msg"))) (EApp (EVar "InvalidIO") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 14)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "StreamFailed") (EVar "Read")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 15)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "StreamFailed") (EVar "Write")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 16)) PWild PWild)) (EVar "SubmissionQueueFull"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 17)) PWild PWild)) (EVar "ProcessBusy"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 18)) PWild (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Validate")) (EApp (EVar "fromHostText") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTCAPABLE: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))))
(DFunDef false "rawError" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid error code"))))
(DTypeSig false "startResult" (TyFun (TyFun (TyCon "ProcessError") (TyCon "ProcessError")) (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "LaunchTicket") (TyVar "p"))))) (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "startResult" (PWild (PCon "Ok" (PVar "p"))) (EApp (EVar "Ok") (EVar "p")))
(DFunDef false "startResult" ((PVar "named") (PCon "Err" (PTuple (PVar "op") (PVar "err") (PVar "msg") (PCon "None")))) (EApp (EVar "Err") (EApp (EVar "StartRejected") (EApp (EVar "named") (EApp (EVar "rawError") (ETuple (EVar "op") (EVar "err") (EVar "msg")))))))
(DFunDef false "startResult" ((PVar "named") (PCon "Err" (PTuple (PVar "op") (PVar "err") (PVar "msg") (PCon "Some" (PVar "ticket"))))) (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EApp (EVar "named") (EApp (EVar "rawError") (ETuple (EVar "op") (EVar "err") (EVar "msg"))))) (EVar "ticket"))))
(DTypeSig true "launchPaths" (TyFun (TyCon "String") (TyFun (TyCon "SpawnOptions") (TyFun (TyCon "ProcessError") (TyCon "ProcessError")))))
(DFunDef false "launchPaths" (PWild (PVar "opts") (PCon "SpawnFailed" (PCon "Chdir") (PVar "e"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Chdir")) (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EApp (EVar "workDirPath") (EFieldAccess (EVar "opts") "workDir"))))))))
(DFunDef false "launchPaths" ((PVar "program") PWild (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) (EApp (EApp (EVar "SpawnFailed") (EVar "ExecImage")) (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EVar "program")))))))
(DFunDef false "launchPaths" ((PVar "program") PWild (PCon "SpawnFailed" (PCon "Validate") (PVar "e"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Validate")) (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EVar "program")))))))
(DFunDef false "launchPaths" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "progressResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchProgress") (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "progressResult" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EApp (EVar "rawError") (EVar "e"))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 0)) (PCon "None") (PCon "None")))) (EApp (EVar "Ok") (EVar "LaunchPending")))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 1)) (PCon "Some" (PVar "p")) (PCon "None")))) (EApp (EVar "Ok") (EApp (EVar "LaunchStarted") (EVar "p"))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 2)) (PCon "None") (PCon "Some" (PVar "e"))))) (EApp (EVar "Ok") (EApp (EVar "LaunchFailed") (EApp (EVar "rawError") (EVar "e")))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 3)) (PCon "None") (PCon "None")))) (EApp (EVar "Ok") (EVar "LaunchAborted")))
(DFunDef false "progressResult" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid launch progress ABI"))))
(DTypeSig true "submit" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchTicket") (TyVar "program")))))))
(DFunDef false "submit" ((PVar "program") (PVar "opts")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "processSubmitRaw") (EVar "program")) (EFieldAccess (EVar "opts") "arguments")) (EApp (EVar "launchDir") (EFieldAccess (EVar "opts") "workDir"))) (EFieldAccess (EVar "opts") "environment")) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdin"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdout"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stderr"))) (EApp (EVar "groupCode") (EFieldAccess (EVar "opts") "group")))))
(DTypeSig true "start" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyCon "Process") (TyVar "program")))))))
(DFunDef false "start" ((PVar "program") (PVar "opts")) (EApp (EApp (EApp (EVar "launch") (EVar "absoluteOnly")) (EVar "program")) (EVar "opts")))
(DTypeSig false "absoluteOnly" (TyCon "Int"))
(DFunDef false "absoluteOnly" () (ELit (LInt 0)))
(DTypeSig false "nameOrAbsolute" (TyCon "Int"))
(DFunDef false "nameOrAbsolute" () (ELit (LInt 2)))
(DTypeSig false "launch" (TyFun (TyCon "Int") (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyCon "Process") (TyVar "program"))))))))
(DFunDef false "launch" ((PVar "reading") (PVar "program") (PVar "opts")) (EApp (EApp (EVar "startResult") (EApp (EApp (EVar "launchPaths") (EVar "program")) (EVar "opts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "processStartRaw") (EVar "program")) (EFieldAccess (EVar "opts") "arguments")) (EApp (EVar "launchDir") (EFieldAccess (EVar "opts") "workDir"))) (EFieldAccess (EVar "opts") "environment")) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdin"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdout"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stderr"))) (EBinOp "+" (EApp (EVar "groupCode") (EFieldAccess (EVar "opts") "group")) (EVar "reading")))))
(DTypeSig true "retryStart" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "retryStart" ((PVar "ticket")) (EApp (EApp (EVar "startResult") (EVar "identity")) (EApp (EVar "processRetryStartRaw") (EVar "ticket"))))
(DTypeSig true "checkStart" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchProgress") (TyApp (TyCon "Process") (TyVar "p")))))))
(DFunDef false "checkStart" ((PVar "ticket")) (EApp (EVar "progressResult") (EApp (EVar "processCheckStartRaw") (EVar "ticket"))))
(DTypeSig true "abortStart" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchProgress") (TyApp (TyCon "Process") (TyVar "p")))))))
(DFunDef false "abortStart" ((PVar "ticket")) (EApp (EVar "progressResult") (EApp (EVar "processAbortStartRaw") (EVar "ticket"))))
(DTypeSig false "exitStatus" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Bool")) (TyCon "ExitStatus")))
(DFunDef false "exitStatus" ((PTuple (PLit (LInt 0)) (PVar "code") PWild)) (EApp (EVar "Exited") (EVar "code")))
(DFunDef false "exitStatus" ((PTuple (PLit (LInt 1)) (PVar "sig") (PVar "core"))) (EApp (EApp (EVar "Signalled") (EVar "sig")) (EVar "core")))
(DFunDef false "exitStatus" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid exit status ABI"))))
(DTypeSig true "pollExit" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "ExitStatus"))))))
(DFunDef false "pollExit" ((PVar "p")) (EMatch (EApp (EVar "processPollExitRaw") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "rawError") (EVar "e")))) (arm (PCon "Ok" (PVar "status")) () (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "exitStatus")) (EVar "status"))))))
(DTypeSig true "closeStdin" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit")))))
(DFunDef false "closeStdin" ((PVar "p")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EVar "processCloseStdinRaw") (EVar "p"))))
(DTypeSig true "signal" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "ProcessSignal") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit"))))))
(DFunDef false "signal" ((PVar "p") (PVar "which")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EVar "processSignalRaw") (EVar "p")) (EApp (EVar "signalCode") (EVar "which")))))
(DTypeSig true "dispose" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit")))))
(DFunDef false "dispose" ((PVar "p")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EVar "processDisposeRaw") (EVar "p"))))
(DTypeSig true "outputStreamCode" (TyFun (TyCon "OutputStream") (TyCon "Int")))
(DFunDef false "outputStreamCode" ((PCon "ChildStdout")) (ELit (LInt 1)))
(DFunDef false "outputStreamCode" ((PCon "ChildStderr")) (ELit (LInt 2)))
(DTypeSig true "tryRead" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "Bytes"))))))))
(DFunDef false "tryRead" ((PVar "p") (PVar "stream") (PVar "limit")) (EMatch (EApp (EApp (EApp (EVar "processTryReadRaw") (EVar "p")) (EApp (EVar "outputStreamCode") (EVar "stream"))) (EVar "limit")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "rawError") (EVar "e")))) (arm (PCon "Ok" (PVar "block")) () (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "adoptByteBlockUnsafe")) (EVar "block"))))))
(DTypeSig true "tryWrite" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "tryWrite" ((PVar "p") (PVar "bytes") (PVar "offset") (PVar "count")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EApp (EApp (EVar "processTryWriteRaw") (EVar "p")) (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (EVar "offset")) (EVar "count"))))
(DTypeSig true "streamFd" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))))))
(DFunDef false "streamFd" ((PVar "p") (PVar "stream")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EVar "processStreamFdRaw") (EVar "p")) (EApp (EVar "pipeStream") (EVar "stream")))))
(DTypeSig false "pipeStream" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "pipeStream" ((PLit (LInt 3))) (ELit (LInt 4)))
(DFunDef false "pipeStream" ((PVar "n")) (EVar "n"))
(DTypeSig true "exitFd" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int")))))
(DFunDef false "exitFd" ((PVar "p")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EVar "processStreamFdRaw") (EVar "p")) (ELit (LInt 3)))))
(DTypeSig true "pid" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int")))))
(DFunDef false "pid" ((PVar "p")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EVar "processPidRaw") (EVar "p"))))
(DData Public "RunOptions" () ((variant "RunOptions" (ConNamed (field "arguments" (TyApp (TyCon "List") (TyCon "String"))) (field "workDir" (TyCon "WorkDir")) (field "environment" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "input" (TyApp (TyCon "Option") (TyCon "Bytes"))) (field "timeoutMs" (TyApp (TyCon "Option") (TyCon "Int"))) (field "outputLimit" (TyApp (TyCon "Option") (TyCon "Int"))) (field "mergeStderr" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "RunOptions")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "RunOptions" ((rf "arguments" (PVar "$der$a0")) (rf "workDir" (PVar "$der$a1")) (rf "environment" (PVar "$der$a2")) (rf "input" (PVar "$der$a3")) (rf "timeoutMs" (PVar "$der$a4")) (rf "outputLimit" (PVar "$der$a5")) (rf "mergeStderr" (PVar "$der$a6"))) false) (PRec "RunOptions" ((rf "arguments" (PVar "$der$b0")) (rf "workDir" (PVar "$der$b1")) (rf "environment" (PVar "$der$b2")) (rf "input" (PVar "$der$b3")) (rf "timeoutMs" (PVar "$der$b4")) (rf "outputLimit" (PVar "$der$b5")) (rf "mergeStderr" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "RunOptions")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "RunOptions" ((rf "arguments" (PVar "$der$a0")) (rf "workDir" (PVar "$der$a1")) (rf "environment" (PVar "$der$a2")) (rf "input" (PVar "$der$a3")) (rf "timeoutMs" (PVar "$der$a4")) (rf "outputLimit" (PVar "$der$a5")) (rf "mergeStderr" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RunOptions {")) (ELit (LString " arguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", workDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", environment = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", input = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", timeoutMs = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", outputLimit = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", mergeStderr = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DTypeSig true "runOptions" (TyCon "RunOptions"))
(DFunDef false "runOptions" () (ERecordCreate "RunOptions" ((fa "arguments" (EListLit)) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "input" (EVar "None")) (fa "timeoutMs" (EVar "None")) (fa "outputLimit" (EVar "None")) (fa "mergeStderr" (EVar "False")))))
(DTypeSig true "inheritOptions" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "RunOptions"))))
(DFunDef false "inheritOptions" (PWild) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EApp (EVar "ownDir") (ELit LUnit))) (fa "environment" (EApp (EVar "environment") (ELit LUnit))))))
(DData Public "RunEnd" () ((variant "Ended" (ConPos (TyCon "ExitStatus"))) (variant "TimedOut" (ConPos (TyCon "ExitStatus"))) (variant "OutputLimited" (ConPos (TyCon "ExitStatus")))) ())
(DImpl true "Eq" ((TyCon "RunEnd")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Ended" (PVar "$der$a0")) (PCon "Ended" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TimedOut" (PVar "$der$a0")) (PCon "TimedOut" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OutputLimited" (PVar "$der$a0")) (PCon "OutputLimited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "RunEnd")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Ended" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Ended ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TimedOut" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TimedOut ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OutputLimited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OutputLimited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "RunResult" ("text") ((variant "RunResult" (ConNamed (field "outcome" (TyCon "RunEnd")) (field "out" (TyVar "text")) (field "err" (TyVar "text"))))) ())
(DImpl true "Eq" ((TyApp (TyCon "RunResult") (TyVar "text"))) ((req "Eq" ((TyVar "text")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "RunResult" ((rf "outcome" (PVar "$der$a0")) (rf "out" (PVar "$der$a1")) (rf "err" (PVar "$der$a2"))) false) (PRec "RunResult" ((rf "outcome" (PVar "$der$b0")) (rf "out" (PVar "$der$b1")) (rf "err" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyApp (TyCon "RunResult") (TyVar "text"))) ((req "Debug" ((TyVar "text")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "RunResult" ((rf "outcome" (PVar "$der$a0")) (rf "out" (PVar "$der$a1")) (rf "err" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RunResult {")) (ELit (LString " outcome = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", out = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", err = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Private "Watch" () ((variant "Watch" (ConNamed (field "outChunks" (TyApp (TyCon "List") (TyCon "Bytes"))) (field "errChunks" (TyApp (TyCon "List") (TyCon "Bytes"))) (field "outOpen" (TyCon "Bool")) (field "errOpen" (TyCon "Bool")) (field "outLeft" (TyApp (TyCon "Option") (TyCon "Int"))) (field "errLeft" (TyApp (TyCon "Option") (TyCon "Int"))) (field "overflowed" (TyCon "Bool")) (field "cutOff" (TyCon "Bool")) (field "status" (TyApp (TyCon "Option") (TyCon "ExitStatus"))) (field "pending" (TyApp (TyCon "Option") (TyTuple (TyCon "Bytes") (TyCon "Int")))) (field "stopAt" (TyApp (TyCon "Option") (TyCon "Float"))) (field "killed" (TyCon "Bool")) (field "idle" (TyCon "Int"))))) ())
(DTypeSig false "graceSec" (TyCon "Float"))
(DFunDef false "graceSec" () (ELit (LFloat 0.2)))
(DTypeSig false "sliceMs" (TyCon "Int"))
(DFunDef false "sliceMs" () (ELit (LInt 20)))
(DTypeSig false "readRounds" (TyCon "Int"))
(DFunDef false "readRounds" () (ELit (LInt 16)))
(DTypeSig false "pipedOptions" (TyFun (TyCon "RunOptions") (TyCon "SpawnOptions")))
(DFunDef false "pipedOptions" ((PVar "opts")) (ERecordCreate "SpawnOptions" ((fa "arguments" (EFieldAccess (EVar "opts") "arguments")) (fa "workDir" (EFieldAccess (EVar "opts") "workDir")) (fa "environment" (EFieldAccess (EVar "opts") "environment")) (fa "stdin" (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "opts") "input")) (EVar "Piped") (EVar "Null"))) (fa "stdout" (EVar "Piped")) (fa "stderr" (EIf (EFieldAccess (EVar "opts") "mergeStderr") (EVar "ToStdout") (EVar "Piped"))) (fa "group" (EVar "OwnGroup")))))
(DTypeSig false "attachedOptions" (TyFun (TyCon "RunOptions") (TyCon "SpawnOptions")))
(DFunDef false "attachedOptions" ((PVar "opts")) (ERecordCreate "SpawnOptions" ((fa "arguments" (EFieldAccess (EVar "opts") "arguments")) (fa "workDir" (EFieldAccess (EVar "opts") "workDir")) (fa "environment" (EFieldAccess (EVar "opts") "environment")) (fa "stdin" (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "opts") "input")) (EVar "Piped") (EVar "Inherit"))) (fa "stdout" (EVar "Inherit")) (fa "stderr" (EIf (EFieldAccess (EVar "opts") "mergeStderr") (EVar "ToStdout") (EVar "Inherit"))) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "keep" (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyApp (TyCon "List") (TyCon "Bytes"))))))
(DFunDef false "keep" (PWild (PVar "bytes") (PVar "chunks")) (EBinOp "::" (EVar "bytes") (EVar "chunks")))
(DTypeSig false "handOn" (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyEffect () (Some "e") (TyCon "Unit")))) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes"))))))))
(DFunDef false "handOn" ((PVar "onOutput") (PVar "stream") (PVar "bytes") (PVar "chunks")) (EBlock (DoExpr (EApp (EApp (EVar "onOutput") (EVar "stream")) (EVar "bytes"))) (DoExpr (EVar "chunks"))))
(DData Private "Drained" () ((variant "Drained" (ConNamed (field "chunks" (TyApp (TyCon "List") (TyCon "Bytes"))) (field "open" (TyCon "Bool")) (field "left" (TyApp (TyCon "Option") (TyCon "Int"))) (field "over" (TyCon "Bool"))))) ())
(DTypeSig false "drain" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Drained") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Drained"))))))))
(DFunDef false "drain" ((PVar "child") (PVar "sink") (PVar "stream") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0)) (PVar "d")) (EApp (EVar "Ok") (EVar "d"))) (clause ((PVar "n") (PVar "d")) (EMatch (EApp (EApp (EApp (EVar "tryRead") (EVar "child")) (EVar "stream")) (ELit (LInt 65536))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "d"))) (arm (PCon "Ok" (PCon "Some" (PVar "bytes"))) () (EIf (EApp (EVar "B.isEmpty") (EVar "bytes")) (EApp (EVar "Ok") (ERecordUpdate (EVar "d") ((fa "open" (EVar "False"))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "taken") (EVar "sink")) (EVar "stream")) (EVar "bytes")) (EVar "d"))))))))) (EApp (EApp (EVar "go") (EVar "readRounds")) (EVar "d0"))))
(DTypeSig false "taken" (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyCon "Drained") (TyEffect () (Some "e") (TyCon "Drained")))))))
(DFunDef false "taken" ((PVar "sink") (PVar "stream") (PVar "bytes") (PVar "d")) (EMatch (EFieldAccess (EVar "d") "left") (arm (PCon "None") () (ERecordUpdate (EVar "d") ((fa "chunks" (EApp (EApp (EApp (EVar "sink") (EVar "stream")) (EVar "bytes")) (EFieldAccess (EVar "d") "chunks")))))) (arm (PCon "Some" (PVar "n")) () (EBlock (DoLet false false (PVar "room") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EVar "n"))) (DoExpr (EIf (EBinOp "<=" (EApp (EVar "B.length") (EVar "bytes")) (EVar "room")) (ERecordUpdate (EVar "d") ((fa "chunks" (EApp (EApp (EApp (EVar "sink") (EVar "stream")) (EVar "bytes")) (EFieldAccess (EVar "d") "chunks"))) (fa "left" (EApp (EVar "Some") (EBinOp "-" (EVar "room") (EApp (EVar "B.length") (EVar "bytes"))))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "B.sliceClamped") (ELit (LInt 0))) (EVar "room")) (EVar "bytes"))) (DoLet false false (PVar "chunks") (EIf (EApp (EVar "B.isEmpty") (EVar "kept")) (EFieldAccess (EVar "d") "chunks") (EApp (EApp (EApp (EVar "sink") (EVar "stream")) (EVar "kept")) (EFieldAccess (EVar "d") "chunks")))) (DoExpr (ERecordUpdate (EVar "d") ((fa "chunks" (EVar "chunks")) (fa "left" (EApp (EVar "Some") (ELit (LInt 0)))) (fa "over" (EVar "True"))))))))))))
(DTypeSig false "pump" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch")))))))
(DFunDef false "pump" ((PVar "child") (PVar "sink") (PVar "w")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pumpOut") (EVar "child")) (EVar "sink")) (EVar "w"))) (ELam ((PVar "w1")) (EApp (EApp (EApp (EVar "pumpErr") (EVar "child")) (EVar "sink")) (EVar "w1")))))
(DTypeSig false "pumpOut" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch")))))))
(DFunDef false "pumpOut" ((PVar "child") (PVar "sink") (PVar "w")) (EIf (EFieldAccess (EVar "w") "outOpen") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ERecordUpdate (EVar "w") ((fa "outChunks" (EFieldAccess (EVar "d") "chunks")) (fa "outOpen" (EFieldAccess (EVar "d") "open")) (fa "outLeft" (EFieldAccess (EVar "d") "left")) (fa "overflowed" (EBinOp "||" (EFieldAccess (EVar "w") "overflowed") (EFieldAccess (EVar "d") "over"))))))) (EApp (EApp (EApp (EApp (EVar "drain") (EVar "child")) (EVar "sink")) (EVar "ChildStdout")) (ERecordCreate "Drained" ((fa "chunks" (EFieldAccess (EVar "w") "outChunks")) (fa "open" (EVar "True")) (fa "left" (EFieldAccess (EVar "w") "outLeft")) (fa "over" (EVar "False")))))) (EApp (EVar "Ok") (EVar "w"))))
(DTypeSig false "pumpErr" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch")))))))
(DFunDef false "pumpErr" ((PVar "child") (PVar "sink") (PVar "w")) (EIf (EFieldAccess (EVar "w") "errOpen") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ERecordUpdate (EVar "w") ((fa "errChunks" (EFieldAccess (EVar "d") "chunks")) (fa "errOpen" (EFieldAccess (EVar "d") "open")) (fa "errLeft" (EFieldAccess (EVar "d") "left")) (fa "overflowed" (EBinOp "||" (EFieldAccess (EVar "w") "overflowed") (EFieldAccess (EVar "d") "over"))))))) (EApp (EApp (EApp (EApp (EVar "drain") (EVar "child")) (EVar "sink")) (EVar "ChildStderr")) (ERecordCreate "Drained" ((fa "chunks" (EFieldAccess (EVar "w") "errChunks")) (fa "open" (EVar "True")) (fa "left" (EFieldAccess (EVar "w") "errLeft")) (fa "over" (EVar "False")))))) (EApp (EVar "Ok") (EVar "w"))))
(DTypeSig false "feed" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch"))))))
(DFunDef false "feed" ((PVar "child") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "pending") (arm (PCon "None") () (EApp (EVar "Ok") (EVar "w"))) (arm (PCon "Some" (PTuple (PVar "bytes") (PVar "offset"))) () (EIf (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "w") "status")) (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes")))) (EApp (EApp (EVar "endInput") (EVar "child")) (EVar "w")) (EMatch (EApp (EApp (EApp (EApp (EVar "tryWrite") (EVar "child")) (EVar "bytes")) (EVar "offset")) (EApp (EApp (EVar "min") (ELit (LInt 65536))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset")))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EVar "Ok") (ERecordUpdate (EVar "w") ((fa "pending" (EApp (EVar "Some") (ETuple (EVar "bytes") (EBinOp "+" (EVar "offset") (EVar "n"))))))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "w"))) (arm (PCon "Err" (PCon "StreamFailed" (PCon "Write") PWild)) () (EApp (EApp (EVar "endInput") (EVar "child")) (EVar "w"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))))))))
(DTypeSig false "endInput" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch"))))))
(DFunDef false "endInput" ((PVar "child") (PVar "w")) (EApp (EApp (EVar "map") (ELam (PWild) (ERecordUpdate (EVar "w") ((fa "pending" (EVar "None")))))) (EApp (EVar "closeStdin") (EVar "child"))))
(DTypeSig false "reap" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch"))))))
(DFunDef false "reap" ((PVar "child") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "status") (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EVar "w"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "status")) (ERecordUpdate (EVar "w") ((fa "status" (EVar "status")))))) (EApp (EVar "pollExit") (EVar "child"))))))
(DTypeSig false "enforce" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) None (TyCon "Watch")))))))
(DFunDef false "enforce" ((PVar "child") (PVar "limit") (PVar "now") (PVar "w")) (EMatch (ETuple (EFieldAccess (EVar "w") "stopAt") (EVar "limit")) (arm (PTuple (PCon "None") PWild) () (EIf (EBinOp "||" (EFieldAccess (EVar "w") "overflowed") (EApp (EApp (EVar "pastDeadline") (EVar "limit")) (EVar "now"))) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EFieldAccess (EVar "w") "status")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a child that just exited has nothing to stop"))) (EApp (EApp (EVar "signal") (EVar "child")) (EVar "Terminate"))) (ELit LUnit))) (DoExpr (ERecordUpdate (EVar "w") ((fa "stopAt" (EApp (EVar "Some") (EVar "now"))) (fa "cutOff" (EFieldAccess (EVar "w") "overflowed")))))) (EVar "w"))) (arm (PTuple (PCon "Some" (PVar "t")) PWild) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "w") "killed")) (EApp (EVar "isNone") (EFieldAccess (EVar "w") "status"))) (EBinOp ">=" (EVar "now") (EBinOp "+" (EVar "t") (EVar "graceSec")))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a child that just exited has nothing to kill"))) (EApp (EApp (EVar "signal") (EVar "child")) (EVar "Kill")))) (DoExpr (ERecordUpdate (EVar "w") ((fa "killed" (EVar "True")))))) (EVar "w")))))
(DTypeSig false "pastDeadline" (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Float") (TyCon "Bool"))))
(DFunDef false "pastDeadline" ((PCon "Some" (PVar "deadline")) (PVar "now")) (EBinOp ">=" (EVar "now") (EVar "deadline")))
(DFunDef false "pastDeadline" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "finished" (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyApp (TyCon "Option") (TyCon "ExitStatus")))))
(DFunDef false "finished" ((PVar "now") (PVar "w")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "w") "outOpen")) (EApp (EVar "not") (EFieldAccess (EVar "w") "errOpen"))) (EApp (EApp (EVar "graceOver") (EVar "now")) (EVar "w"))) (EFieldAccess (EVar "w") "status") (EVar "None")))
(DTypeSig false "graceOver" (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyCon "Bool"))))
(DFunDef false "graceOver" ((PVar "now") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "stopAt") (arm (PCon "Some" (PVar "t")) () (EBinOp ">=" (EVar "now") (EBinOp "+" (EVar "t") (EVar "graceSec")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "untilClock" (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "untilClock" ((PVar "limit") (PVar "now") (PVar "w")) (EMatch (ETuple (EFieldAccess (EVar "w") "stopAt") (EVar "limit")) (arm (PTuple (PCon "None") (PCon "Some" (PVar "deadline"))) () (EApp (EVar "Some") (EApp (EVar "ceilMs") (EBinOp "-" (EVar "deadline") (EVar "now"))))) (arm (PTuple (PCon "Some" (PVar "t")) PWild) () (EIf (EFieldAccess (EVar "w") "killed") (EVar "None") (EApp (EVar "Some") (EApp (EVar "ceilMs") (EBinOp "-" (EBinOp "+" (EVar "t") (EVar "graceSec")) (EVar "now")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "ceilMs" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "ceilMs" ((PVar "sec")) (EBinOp "+" (EApp (EVar "floatToInt") (EApp (EApp (EVar "min") (ELit (LFloat 86400000.0))) (EBinOp "*" (EVar "sec") (ELit (LFloat 1000.0))))) (ELit (LInt 1))))
(DTypeSig false "interests" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Watch") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "interests" ((PTuple (PVar "fin") (PVar "fout") (PVar "ferr") (PVar "fexit")) (PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EFieldAccess (EVar "w") "outOpen") (EListLit (ETuple (EVar "fout") (ELit (LInt 1)))) (EListLit)) (EIf (EFieldAccess (EVar "w") "errOpen") (EListLit (ETuple (EVar "ferr") (ELit (LInt 1)))) (EListLit))) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "w") "pending")) (EListLit (ETuple (EVar "fin") (ELit (LInt 2)))) (EListLit))) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "w") "status")) (EBinOp ">=" (EVar "fexit") (ELit (LInt 0)))) (EListLit (ETuple (EVar "fexit") (ELit (LInt 1)))) (EListLit))))
(DTypeSig false "nap" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyEffect ("Clock") None (TyCon "Watch")))))))
(DFunDef false "nap" ((PVar "fds") (PVar "limit") (PVar "now") (PVar "w")) (EBlock (DoLet false false (PVar "due") (EMatch (EApp (EApp (EApp (EVar "untilClock") (EVar "limit")) (EVar "now")) (EVar "w")) (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "min") (EVar "sliceMs")) (EVar "ms")))) (arm (PCon "None") () (EVar "sliceMs")))) (DoExpr (EMatch (EApp (EApp (EVar "interests") (EVar "fds")) (EVar "w")) (arm (PList) () (EBlock (DoExpr (EApp (EVar "sleepMs") (EApp (EApp (EVar "idleMs") (EFieldAccess (EVar "w") "idle")) (EVar "due")))) (DoExpr (ERecordUpdate (EVar "w") ((fa "idle" (EBinOp "+" (EFieldAccess (EVar "w") "idle") (ELit (LInt 1))))))))) (arm (PVar "wanted") () (EBlock (DoLet false false (PVar "fdArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "wanted")))) (DoLet false false (PVar "wantArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "wanted")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ioPoll") (EVar "fdArray")) (EVar "wantArray")) (EVar "due")) (arm (PCon "Ok" PWild) () (ERecordUpdate (EVar "w") ((fa "idle" (ELit (LInt 0)))))) (arm (PCon "Err" PWild) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 1)))) (DoExpr (ERecordUpdate (EVar "w") ((fa "idle" (ELit (LInt 0))))))))))))))))
(DTypeSig false "idleMs" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "idleMs" ((PVar "idle") (PVar "due")) (EIf (EBinOp "<" (EVar "idle") (ELit (LInt 40))) (ELit (LInt 0)) (EIf (EBinOp "<" (EVar "idle") (ELit (LInt 60))) (ELit (LInt 1)) (EIf (EVar "otherwise") (EApp (EApp (EVar "min") (EVar "due")) (ELit (LInt 5))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "look" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch")))))))
(DFunDef false "look" ((PVar "child") (PVar "sink") (PVar "w")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pump") (EVar "child")) (EVar "sink")) (EVar "w"))) (ELam ((PVar "w1")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "feed") (EVar "child")) (EVar "w1"))) (ELam ((PVar "w2")) (EApp (EApp (EVar "reap") (EVar "child")) (EVar "w2")))))))
(DTypeSig false "supervise" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p")) "Clock") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyTuple (TyCon "ExitStatus") (TyCon "Watch"))))))))))
(DFunDef false "supervise" ((PVar "child") (PVar "sink") (PVar "fds") (PVar "limit") (PVar "w0")) (ELetGroup ((lgb "go" (clause ((PVar "w")) (EMatch (EApp (EApp (EApp (EVar "look") (EVar "child")) (EVar "sink")) (EVar "w")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "w1")) () (EBlock (DoLet false false (PVar "now") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "finished") (EVar "now")) (EVar "w1")) (arm (PCon "Some" (PVar "status")) () (EApp (EVar "Ok") (ETuple (EVar "status") (EVar "w1")))) (arm (PCon "None") () (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "nap") (EVar "fds")) (EVar "limit")) (EVar "now")) (EApp (EApp (EApp (EApp (EVar "enforce") (EVar "child")) (EVar "limit")) (EVar "now")) (EVar "w1"))))))))))))) (EApp (EVar "go") (EVar "w0"))))
(DTypeSig false "awaitExit" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p")) "Clock") None (TyCon "Unit")))))
(DFunDef false "awaitExit" (PWild (PLit (LInt 0))) (ELit LUnit))
(DFunDef false "awaitExit" ((PVar "child") (PVar "n")) (EMatch (EApp (EVar "pollExit") (EVar "child")) (arm (PCon "Ok" (PCon "None")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "awaitExit") (EVar "child")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "abandon" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p")) "Clock") None (TyCon "Unit"))))
(DFunDef false "abandon" ((PVar "child")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a child that already exited has nothing to kill"))) (EApp (EApp (EVar "signal") (EVar "child")) (EVar "Kill")))) (DoExpr (EApp (EApp (EVar "awaitExit") (EVar "child")) (ELit (LInt 500)))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the handle is released when the child has exited"))) (EApp (EVar "dispose") (EVar "child"))))))
(DTypeSig false "cancelLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p")) "Clock") None (TyCon "Unit")))))
(DFunDef false "cancelLaunch" (PWild (PLit (LInt 0))) (ELit LUnit))
(DFunDef false "cancelLaunch" ((PVar "ticket") (PVar "n")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchPending")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "cancelLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm (PCon "Ok" (PCon "LaunchStarted" (PVar "child"))) () (EApp (EVar "abandon") (EVar "child"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "watchOf" (TyFun (TyCon "SpawnOptions") (TyFun (TyApp (TyCon "Option") (TyCon "Bytes")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Watch")))))
(DFunDef false "watchOf" ((PVar "spawn") (PVar "input") (PVar "outputLimit")) (ERecordCreate "Watch" ((fa "outChunks" (EListLit)) (fa "errChunks" (EListLit)) (fa "outOpen" (EBinOp "==" (EFieldAccess (EVar "spawn") "stdout") (EVar "Piped"))) (fa "errOpen" (EBinOp "==" (EFieldAccess (EVar "spawn") "stderr") (EVar "Piped"))) (fa "outLeft" (EVar "outputLimit")) (fa "errLeft" (EVar "outputLimit")) (fa "overflowed" (EVar "False")) (fa "cutOff" (EVar "False")) (fa "status" (EVar "None")) (fa "pending" (EApp (EApp (EVar "map") (ELam ((PVar "bytes")) (ETuple (EVar "bytes") (ELit (LInt 0))))) (EVar "input"))) (fa "stopAt" (EVar "None")) (fa "killed" (EVar "False")) (fa "idle" (ELit (LInt 0))))))
(DTypeSig false "drive" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "SpawnOptions") (TyFun (TyCon "RunOptions") (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyEffect ((atom "Exec" (name "p")) "Clock") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyTuple (TyCon "RunEnd") (TyCon "Watch")))))))))
(DFunDef false "drive" ((PVar "child") (PVar "spawn") (PVar "opts") (PVar "sink")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "limit") (EApp (EApp (EVar "map") (ELam ((PVar "ms")) (EBinOp "+" (EVar "t0") (EBinOp "/" (EApp (EVar "intToFloat") (EVar "ms")) (ELit (LFloat 1000.0)))))) (EFieldAccess (EVar "opts") "timeoutMs"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "streamFds") (EVar "child")) (EVar "spawn"))) (ELam ((PVar "fds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "supervise") (EVar "child")) (EVar "sink")) (EVar "fds")) (EVar "limit")) (EApp (EApp (EApp (EVar "watchOf") (EVar "spawn")) (EFieldAccess (EVar "opts") "input")) (EFieldAccess (EVar "opts") "outputLimit")))) (ELam ((PVar "ended")) (ELet false (PTuple (PVar "status") (PVar "w")) (EVar "ended") (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "runEnd") (EVar "status")) (EVar "w")) (EVar "w")))))))))))
(DTypeSig false "runEnd" (TyFun (TyCon "ExitStatus") (TyFun (TyCon "Watch") (TyCon "RunEnd"))))
(DFunDef false "runEnd" ((PVar "status") (PVar "w")) (EIf (EFieldAccess (EVar "w") "cutOff") (EApp (EVar "OutputLimited") (EVar "status")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "w") "stopAt")) (EApp (EVar "TimedOut") (EVar "status")) (EIf (EVar "otherwise") (EApp (EVar "Ended") (EVar "status")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "runWith" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyFun (TyCon "RunOptions") (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyEffect ((atom "Exec" (name "program")) "Clock") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyTuple (TyCon "RunEnd") (TyCon "Watch")))))))))
(DFunDef false "runWith" ((PVar "program") (PVar "spawn") (PVar "opts") (PVar "sink")) (EMatch (EApp (EApp (EApp (EVar "launch") (EVar "nameOrAbsolute")) (EVar "program")) (EVar "spawn")) (arm (PCon "Err" (PCon "StartRejected" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Err" (PCon "StartCleanupPending" (PVar "e") (PVar "ticket"))) () (EBlock (DoExpr (EApp (EApp (EVar "cancelLaunch") (EVar "ticket")) (ELit (LInt 1000)))) (DoExpr (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "child")) () (EMatch (EApp (EApp (EApp (EApp (EVar "drive") (EVar "child")) (EVar "spawn")) (EVar "opts")) (EVar "sink")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "abandon") (EVar "child"))) (DoExpr (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "result")) () (EApp (EApp (EVar "map") (ELam (PWild) (EVar "result"))) (EApp (EVar "dispose") (EVar "child"))))))))
(DTypeSig false "streamFds" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "streamFds" ((PVar "child") (PVar "spawn")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pipedFd") (EVar "child")) (EFieldAccess (EVar "spawn") "stdin")) (ELit (LInt 0)))) (ELam ((PVar "fin")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pipedFd") (EVar "child")) (EFieldAccess (EVar "spawn") "stdout")) (ELit (LInt 1)))) (ELam ((PVar "fout")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pipedFd") (EVar "child")) (EFieldAccess (EVar "spawn") "stderr")) (ELit (LInt 2)))) (ELam ((PVar "ferr")) (EApp (EVar "Ok") (ETuple (EVar "fin") (EVar "fout") (EVar "ferr") (EApp (EApp (EVar "resultOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "exitFd") (EVar "child"))))))))))))
(DTypeSig false "pipedFd" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "PipeChoice") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int")))))))
(DFunDef false "pipedFd" ((PVar "child") (PCon "Piped") (PVar "stream")) (EApp (EApp (EVar "streamFd") (EVar "child")) (EVar "stream")))
(DFunDef false "pipedFd" (PWild PWild PWild) (EApp (EVar "Ok") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DTypeSig true "runBytes" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyEffect ((atom "Exec" (name "program")) "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "RunResult") (TyCon "Bytes")))))))
(DFunDef false "runBytes" ((PVar "program") (PVar "opts")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "outcome") (PVar "w"))) (ERecordCreate "RunResult" ((fa "outcome" (EVar "outcome")) (fa "out" (EApp (EVar "B.concat") (EApp (EVar "reverse") (EFieldAccess (EVar "w") "outChunks")))) (fa "err" (EApp (EVar "B.concat") (EApp (EVar "reverse") (EFieldAccess (EVar "w") "errChunks")))))))) (EApp (EApp (EApp (EApp (EVar "runWith") (EVar "program")) (EApp (EVar "pipedOptions") (EVar "opts"))) (EVar "opts")) (EVar "keep"))))
(DTypeSig true "runStreaming" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyEffect () (Some "e") (TyCon "Unit")))) (TyEffect ((atom "Exec" (name "program")) "Clock") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "RunEnd")))))))
(DFunDef false "runStreaming" ((PVar "program") (PVar "opts") (PVar "onOutput")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "runWith") (EVar "program")) (EApp (EVar "pipedOptions") (EVar "opts"))) (EVar "opts")) (EApp (EVar "handOn") (EVar "onOutput")))))
(DTypeSig true "run" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyEffect ((atom "Exec" (name "program")) "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "RunResult") (TyCon "String")))))))
(DFunDef false "run" ((PVar "program") (PVar "opts")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ERecordCreate "RunResult" ((fa "outcome" (EFieldAccess (EVar "r") "outcome")) (fa "out" (EApp (EVar "B.decodeUtf8Lossy") (EFieldAccess (EVar "r") "out"))) (fa "err" (EApp (EVar "B.decodeUtf8Lossy") (EFieldAccess (EVar "r") "err"))))))) (EApp (EApp (EVar "runBytes") (EVar "program")) (EVar "opts"))))
(DTypeSig true "runAttached" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyEffect ((atom "Exec" (name "program")) "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "RunEnd"))))))
(DFunDef false "runAttached" ((PVar "program") (PVar "opts")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "opts") "outputLimit")) (EApp (EVar "Err") (EApp (EVar "InvalidSpawn") (ELit (LString "runAttached reads no output, so it takes no outputLimit; use run or runStreaming")))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "runWith") (EVar "program")) (EApp (EVar "attachedOptions") (EVar "opts"))) (EVar "opts")) (EVar "keep")))))
(DUse false (UseGroup ("test") ((mem "expectTrue" false))))
(DTest false "launch progress decodes pending, failed, and aborted shapes" (EBlock (DoLet false false (PVar "pending") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 0)) (EVar "None") (EVar "None"))))) (DoLet false false (PVar "failed") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 2)) (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 12)) (ELit (LInt 0)) (ELit (LString "cancelled")))))))) (DoLet false false (PVar "aborted") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 3)) (EVar "None") (EVar "None"))))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "pending") (EVar "failed") (EVar "aborted")) (arm (PTuple (PCon "Ok" (PCon "LaunchPending")) (PCon "Ok" (PCon "LaunchFailed" (PCon "LaunchCancelled"))) (PCon "Ok" (PCon "LaunchAborted"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "stream errors preserve operation and busy state" (EApp (EVar "expectTrue") (EMatch (ETuple (EApp (EVar "rawError") (ETuple (ELit (LInt 13)) (ELit (LInt 0)) (ELit (LString "bad")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 14)) (ELit (LInt 5)) (ELit (LString "read")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 15)) (ELit (LInt 32)) (ELit (LString "write")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 17)) (ELit (LInt 0)) (ELit (LString "busy"))))) (arm (PTuple (PCon "InvalidIO" (PLit (LString "bad"))) (PCon "StreamFailed" (PCon "Read") (PVar "readError")) (PCon "StreamFailed" (PCon "Write") (PVar "writeError")) (PCon "ProcessBusy")) () (EBinOp "==" (ETuple (EFieldAccess (EVar "readError") "code") (EFieldAccess (EVar "writeError") "code")) (ETuple (ELit (LString "EIO")) (ELit (LString "EPIPE"))))) (arm PWild () (EVar "False")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("io_error") ((mem "IoError" true) (mem "fromHostText" false) (mem "kindOf" false))))
(DUse false (UseAlias ("io_error") "IoError"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DData Public "PipeChoice" () ((variant "Piped" (ConPos)) (variant "Null" (ConPos)) (variant "Inherit" (ConPos)) (variant "ToStdout" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PipeChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Piped") (PCon "Piped")) () (EVar "True")) (arm (PTuple (PCon "Null") (PCon "Null")) () (EVar "True")) (arm (PTuple (PCon "Inherit") (PCon "Inherit")) () (EVar "True")) (arm (PTuple (PCon "ToStdout") (PCon "ToStdout")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PipeChoice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Piped") () (ELit (LString "Piped"))) (arm (PCon "Null") () (ELit (LString "Null"))) (arm (PCon "Inherit") () (ELit (LString "Inherit"))) (arm (PCon "ToStdout") () (ELit (LString "ToStdout")))))))
(DData Public "GroupChoice" () ((variant "SameGroup" (ConPos)) (variant "OwnGroup" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GroupChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SameGroup") (PCon "SameGroup")) () (EVar "True")) (arm (PTuple (PCon "OwnGroup") (PCon "OwnGroup")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "GroupChoice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SameGroup") () (ELit (LString "SameGroup"))) (arm (PCon "OwnGroup") () (ELit (LString "OwnGroup")))))))
(DData Public "ProcessSignal" () ((variant "Terminate" (ConPos)) (variant "Kill" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessSignal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Terminate") (PCon "Terminate")) () (EVar "True")) (arm (PTuple (PCon "Kill") (PCon "Kill")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessSignal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Terminate") () (ELit (LString "Terminate"))) (arm (PCon "Kill") () (ELit (LString "Kill")))))))
(DData Abstract "WorkDir" () ((variant "WorkDir" (ConPos (TyCon "String"))) (variant "OwnDir" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "WorkDir")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "WorkDir" (PVar "$der$a0")) (PCon "WorkDir" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnDir" (PVar "$der$a0")) (PCon "OwnDir" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WorkDir")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "WorkDir" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WorkDir ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnDir" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnDir ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "rootDir" (TyCon "WorkDir"))
(DFunDef false "rootDir" () (EApp (EVar "WorkDir") (ELit (LString "/"))))
(DTypeSig true "ownDir" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "WorkDir"))))
(DFunDef false "ownDir" (PWild) (EMatch (EApp (EVar "currentDir") (ELit LUnit)) (arm (PCon "Ok" (PVar "dir")) () (EApp (EVar "OwnDir") (EVar "dir"))) (arm (PCon "Err" PWild) () (EVar "rootDir"))))
(DTypeSig true "workDirAt" (TyFun (TyNamed "dir" (TyCon "String")) (TyEffect ((atom "FileRead" (name "dir"))) None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "WorkDir")))))
(DFunDef false "workDirAt" ((PVar "dir")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "stringStartsWith") (ELit (LString "/"))) (EVar "dir"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "IoError.newAt") (EVar "dir")) (EVar "IoError.InvalidInput")) (ELit (LString "a working directory is an absolute path")))) (EMatch (EApp (EVar "statFile") (EVar "dir")) (arm (PCon "Ok" (PTuple PWild (PCon "True") PWild PWild)) () (EMatch (EApp (EVar "canonicalizePath") (EVar "dir")) (arm (PCon "Ok" (PVar "resolved")) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "resolved") (EVar "dir")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "�"))) (EVar "resolved")))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "IoError.newAt") (EVar "dir")) (EVar "IoError.InvalidData")) (ELit (LString "the path it resolves to holds a byte that is not valid UTF-8, or U+FFFD, and is not the path as written")))) (EApp (EVar "Ok") (EApp (EVar "WorkDir") (EVar "resolved"))))) (arm (PCon "Err" (PVar "host")) () (EApp (EVar "Err") (EApp (EApp (EVar "IoError.fromHostTextAt") (EVar "dir")) (EVar "host")))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "IoError.newAt") (EVar "dir")) (EVar "IoError.NotADirectory")) (ELit (LString "not a directory"))))) (arm (PCon "Err" (PVar "host")) () (EApp (EVar "Err") (EApp (EApp (EVar "IoError.fromHostTextAt") (EVar "dir")) (EVar "host")))))))
(DTypeSig true "workDirPath" (TyFun (TyCon "WorkDir") (TyCon "String")))
(DFunDef false "workDirPath" ((PCon "WorkDir" (PVar "dir"))) (EVar "dir"))
(DFunDef false "workDirPath" ((PCon "OwnDir" (PVar "dir"))) (EVar "dir"))
(DTypeSig false "launchDir" (TyFun (TyCon "WorkDir") (TyCon "String")))
(DFunDef false "launchDir" ((PCon "WorkDir" (PVar "dir"))) (EVar "dir"))
(DFunDef false "launchDir" ((PCon "OwnDir" PWild)) (ELit (LString ".")))
(DData Public "SpawnOptions" () ((variant "SpawnOptions" (ConNamed (field "arguments" (TyApp (TyCon "List") (TyCon "String"))) (field "workDir" (TyCon "WorkDir")) (field "environment" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "stdin" (TyCon "PipeChoice")) (field "stdout" (TyCon "PipeChoice")) (field "stderr" (TyCon "PipeChoice")) (field "group" (TyCon "GroupChoice"))))) ())
(DImpl true "Eq" ((TyCon "SpawnOptions")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SpawnOptions" ((rf "arguments" (PVar "$der$a0")) (rf "workDir" (PVar "$der$a1")) (rf "environment" (PVar "$der$a2")) (rf "stdin" (PVar "$der$a3")) (rf "stdout" (PVar "$der$a4")) (rf "stderr" (PVar "$der$a5")) (rf "group" (PVar "$der$a6"))) false) (PRec "SpawnOptions" ((rf "arguments" (PVar "$der$b0")) (rf "workDir" (PVar "$der$b1")) (rf "environment" (PVar "$der$b2")) (rf "stdin" (PVar "$der$b3")) (rf "stdout" (PVar "$der$b4")) (rf "stderr" (PVar "$der$b5")) (rf "group" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "SpawnOptions")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SpawnOptions" ((rf "arguments" (PVar "$der$a0")) (rf "workDir" (PVar "$der$a1")) (rf "environment" (PVar "$der$a2")) (rf "stdin" (PVar "$der$a3")) (rf "stdout" (PVar "$der$a4")) (rf "stderr" (PVar "$der$a5")) (rf "group" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SpawnOptions {")) (ELit (LString " arguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", workDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", environment = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", stdin = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", stdout = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", stderr = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", group = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DTypeSig true "spawnOptions" (TyCon "SpawnOptions"))
(DFunDef false "spawnOptions" () (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit)) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Inherit")) (fa "stdout" (EVar "Inherit")) (fa "stderr" (EVar "Inherit")) (fa "group" (EVar "SameGroup")))))
(DData Public "ProcessOperation" () ((variant "Validate" (ConPos)) (variant "Pipe" (ConPos)) (variant "Fork" (ConPos)) (variant "Chdir" (ConPos)) (variant "ExecImage" (ConPos)) (variant "Wait" (ConPos)) (variant "Close" (ConPos)) (variant "LaunchHandshake" (ConPos)) (variant "Read" (ConPos)) (variant "Write" (ConPos)) (variant "StreamLookup" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessOperation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Validate") (PCon "Validate")) () (EVar "True")) (arm (PTuple (PCon "Pipe") (PCon "Pipe")) () (EVar "True")) (arm (PTuple (PCon "Fork") (PCon "Fork")) () (EVar "True")) (arm (PTuple (PCon "Chdir") (PCon "Chdir")) () (EVar "True")) (arm (PTuple (PCon "ExecImage") (PCon "ExecImage")) () (EVar "True")) (arm (PTuple (PCon "Wait") (PCon "Wait")) () (EVar "True")) (arm (PTuple (PCon "Close") (PCon "Close")) () (EVar "True")) (arm (PTuple (PCon "LaunchHandshake") (PCon "LaunchHandshake")) () (EVar "True")) (arm (PTuple (PCon "Read") (PCon "Read")) () (EVar "True")) (arm (PTuple (PCon "Write") (PCon "Write")) () (EVar "True")) (arm (PTuple (PCon "StreamLookup") (PCon "StreamLookup")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessOperation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Validate") () (ELit (LString "Validate"))) (arm (PCon "Pipe") () (ELit (LString "Pipe"))) (arm (PCon "Fork") () (ELit (LString "Fork"))) (arm (PCon "Chdir") () (ELit (LString "Chdir"))) (arm (PCon "ExecImage") () (ELit (LString "ExecImage"))) (arm (PCon "Wait") () (ELit (LString "Wait"))) (arm (PCon "Close") () (ELit (LString "Close"))) (arm (PCon "LaunchHandshake") () (ELit (LString "LaunchHandshake"))) (arm (PCon "Read") () (ELit (LString "Read"))) (arm (PCon "Write") () (ELit (LString "Write"))) (arm (PCon "StreamLookup") () (ELit (LString "StreamLookup")))))))
(DData Public "ProcessError" () ((variant "InvalidSpawn" (ConPos (TyCon "String"))) (variant "SpawnFailed" (ConPos (TyCon "ProcessOperation") (TyCon "IoError"))) (variant "ProcessClosed" (ConPos)) (variant "StillRunning" (ConPos)) (variant "WaitFailed" (ConPos (TyCon "IoError"))) (variant "CloseFailed" (ConPos (TyCon "IoError"))) (variant "Unsupported" (ConPos (TyCon "String"))) (variant "LaunchCancelled" (ConPos)) (variant "InvalidIO" (ConPos (TyCon "String"))) (variant "StreamFailed" (ConPos (TyCon "ProcessOperation") (TyCon "IoError"))) (variant "SubmissionQueueFull" (ConPos)) (variant "ProcessBusy" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InvalidSpawn" (PVar "$der$a0")) (PCon "InvalidSpawn" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SpawnFailed" (PVar "$der$a0") (PVar "$der$a1")) (PCon "SpawnFailed" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ProcessClosed") (PCon "ProcessClosed")) () (EVar "True")) (arm (PTuple (PCon "StillRunning") (PCon "StillRunning")) () (EVar "True")) (arm (PTuple (PCon "WaitFailed" (PVar "$der$a0")) (PCon "WaitFailed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CloseFailed" (PVar "$der$a0")) (PCon "CloseFailed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unsupported" (PVar "$der$a0")) (PCon "Unsupported" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LaunchCancelled") (PCon "LaunchCancelled")) () (EVar "True")) (arm (PTuple (PCon "InvalidIO" (PVar "$der$a0")) (PCon "InvalidIO" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "StreamFailed" (PVar "$der$a0") (PVar "$der$a1")) (PCon "StreamFailed" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "SubmissionQueueFull") (PCon "SubmissionQueueFull")) () (EVar "True")) (arm (PTuple (PCon "ProcessBusy") (PCon "ProcessBusy")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "InvalidSpawn" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidSpawn ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SpawnFailed" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SpawnFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ProcessClosed") () (ELit (LString "ProcessClosed"))) (arm (PCon "StillRunning") () (ELit (LString "StillRunning"))) (arm (PCon "WaitFailed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WaitFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CloseFailed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CloseFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Unsupported" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Unsupported ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LaunchCancelled") () (ELit (LString "LaunchCancelled"))) (arm (PCon "InvalidIO" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidIO ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "StreamFailed" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "StreamFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "SubmissionQueueFull") () (ELit (LString "SubmissionQueueFull"))) (arm (PCon "ProcessBusy") () (ELit (LString "ProcessBusy")))))))
(DData Public "OutputStream" () ((variant "ChildStdout" (ConPos)) (variant "ChildStderr" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OutputStream")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ChildStdout") (PCon "ChildStdout")) () (EVar "True")) (arm (PTuple (PCon "ChildStderr") (PCon "ChildStderr")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OutputStream")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ChildStdout") () (ELit (LString "ChildStdout"))) (arm (PCon "ChildStderr") () (ELit (LString "ChildStderr")))))))
(DData Public "ExitStatus" () ((variant "Exited" (ConPos (TyCon "Int"))) (variant "Signalled" (ConPos (TyCon "Int") (TyCon "Bool")))) ())
(DImpl true "Eq" ((TyCon "ExitStatus")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Exited" (PVar "$der$a0")) (PCon "Exited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Signalled" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Signalled" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ExitStatus")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Exited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Exited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Signalled" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Signalled ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "StartError" ("ticket") ((variant "StartRejected" (ConPos (TyCon "ProcessError"))) (variant "StartCleanupPending" (ConPos (TyCon "ProcessError") (TyVar "ticket")))) ())
(DData Public "LaunchProgress" ("process") ((variant "LaunchPending" (ConPos)) (variant "LaunchStarted" (ConPos (TyVar "process"))) (variant "LaunchFailed" (ConPos (TyCon "ProcessError"))) (variant "LaunchAborted" (ConPos))) ())
(DImpl true "Debug" ((TyApp (TyCon "StartError") (TyVar "ticket"))) () ((im "debug" ((PCon "StartRejected" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "StartRejected ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDisplayWrap") (EApp (EMethodRef "debug") (EVar "e"))))) (ELit (LString "")))) (im "debug" ((PCon "StartCleanupPending" (PVar "e") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "StartCleanupPending ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDisplayWrap") (EApp (EMethodRef "debug") (EVar "e"))))) (ELit (LString " <ticket>"))))))
(DImpl true "Debug" ((TyApp (TyCon "LaunchProgress") (TyVar "process"))) () ((im "debug" ((PCon "LaunchPending")) (ELit (LString "LaunchPending"))) (im "debug" ((PCon "LaunchStarted" PWild)) (ELit (LString "LaunchStarted <process>"))) (im "debug" ((PCon "LaunchFailed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "LaunchFailed ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDisplayWrap") (EApp (EMethodRef "debug") (EVar "e"))))) (ELit (LString "")))) (im "debug" ((PCon "LaunchAborted")) (ELit (LString "LaunchAborted")))))
(DImpl true "Display" ((TyCon "ProcessError")) () ((im "display" ((PCon "InvalidSpawn" (PVar "why"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the process options were refused: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (im "display" ((PCon "SpawnFailed" (PVar "op") (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not start the program: ")) (EApp (EVar "$core.display") (EApp (EVar "stepText") (EVar "op")))) (ELit (LString " failed: "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))) (im "display" ((PCon "ProcessClosed")) (ELit (LString "the process handle is closed"))) (im "display" ((PCon "StillRunning")) (ELit (LString "the process is still running"))) (im "display" ((PCon "WaitFailed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "could not collect the exit status: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))) (im "display" ((PCon "CloseFailed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "could not close a process stream: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))) (im "display" ((PCon "Unsupported" (PVar "why"))) (EBinOp "++" (EBinOp "++" (ELit (LString "child processes are not supported here: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (im "display" ((PCon "LaunchCancelled")) (ELit (LString "the launch was cancelled"))) (im "display" ((PCon "InvalidIO" (PVar "why"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a process stream request was out of range: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (im "display" ((PCon "StreamFailed" (PVar "op") (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "stepText") (EVar "op")))) (ELit (LString " on a process stream failed: "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))) (im "display" ((PCon "SubmissionQueueFull")) (ELit (LString "too many launches are pending"))) (im "display" ((PCon "ProcessBusy")) (ELit (LString "another operation on this process is in progress")))))
(DImpl true "Display" ((TyApp (TyCon "StartError") (TyVar "ticket"))) () ((im "display" ((PCon "StartRejected" (PVar "e"))) (EApp (EMethodRef "display") (EVar "e"))) (im "display" ((PCon "StartCleanupPending" (PVar "e") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "; a child may still exist until the launch is settled with retryStart, checkStart or abortStart"))))))
(DTypeSig false "stepText" (TyFun (TyCon "ProcessOperation") (TyCon "String")))
(DFunDef false "stepText" ((PCon "Validate")) (ELit (LString "checking the program and options")))
(DFunDef false "stepText" ((PCon "Pipe")) (ELit (LString "connecting its streams")))
(DFunDef false "stepText" ((PCon "Fork")) (ELit (LString "creating the child")))
(DFunDef false "stepText" ((PCon "Chdir")) (ELit (LString "entering its working directory")))
(DFunDef false "stepText" ((PCon "ExecImage")) (ELit (LString "running it")))
(DFunDef false "stepText" ((PCon "Wait")) (ELit (LString "waiting for it")))
(DFunDef false "stepText" ((PCon "Close")) (ELit (LString "closing a stream")))
(DFunDef false "stepText" ((PCon "LaunchHandshake")) (ELit (LString "reading its launch report")))
(DFunDef false "stepText" ((PCon "Read")) (ELit (LString "reading")))
(DFunDef false "stepText" ((PCon "Write")) (ELit (LString "writing")))
(DFunDef false "stepText" ((PCon "StreamLookup")) (ELit (LString "finding a stream")))
(DTypeSig false "hostError" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "IoError"))))
(DFunDef false "hostError" ((PVar "number") (PVar "step")) (EBlock (DoLet false false (PVar "code") (EApp (EVar "errnoCode") (EVar "number"))) (DoExpr (ERecordCreate "IoError" ((fa "kind" (EApp (EVar "kindOf") (EVar "code"))) (fa "code" (EVar "code")) (fa "subject" (EVar "None")) (fa "message" (EApp (EApp (EVar "hostMessage") (EVar "number")) (EVar "step"))))))))
(DTypeSig false "hostMessage" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "hostMessage" ((PLit (LInt 0)) (PVar "step")) (EVar "step"))
(DFunDef false "hostMessage" (PWild (PLit (LString "interpreter missing"))) (ELit (LString "the file exists; the interpreter its #! line names was not found")))
(DFunDef false "hostMessage" ((PLit (LInt 13)) (PVar "step")) (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "permission denied: "))) (EVar "step")) (EVar "step") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "hostMessage" ((PVar "number") PWild) (EApp (EVar "errnoText") (EVar "number")))
(DTypeSig false "errnoCode" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "errnoCode" ((PLit (LInt 1))) (ELit (LString "EPERM")))
(DFunDef false "errnoCode" ((PLit (LInt 2))) (ELit (LString "ENOENT")))
(DFunDef false "errnoCode" ((PLit (LInt 4))) (ELit (LString "EINTR")))
(DFunDef false "errnoCode" ((PLit (LInt 5))) (ELit (LString "EIO")))
(DFunDef false "errnoCode" ((PLit (LInt 7))) (ELit (LString "E2BIG")))
(DFunDef false "errnoCode" ((PLit (LInt 8))) (ELit (LString "ENOEXEC")))
(DFunDef false "errnoCode" ((PLit (LInt 9))) (ELit (LString "EBADF")))
(DFunDef false "errnoCode" ((PLit (LInt 10))) (ELit (LString "ECHILD")))
(DFunDef false "errnoCode" ((PLit (LInt 11))) (ELit (LString "EAGAIN")))
(DFunDef false "errnoCode" ((PLit (LInt 12))) (ELit (LString "ENOMEM")))
(DFunDef false "errnoCode" ((PLit (LInt 13))) (ELit (LString "EACCES")))
(DFunDef false "errnoCode" ((PLit (LInt 20))) (ELit (LString "ENOTDIR")))
(DFunDef false "errnoCode" ((PLit (LInt 21))) (ELit (LString "EISDIR")))
(DFunDef false "errnoCode" ((PLit (LInt 22))) (ELit (LString "EINVAL")))
(DFunDef false "errnoCode" ((PLit (LInt 23))) (ELit (LString "ENFILE")))
(DFunDef false "errnoCode" ((PLit (LInt 24))) (ELit (LString "EMFILE")))
(DFunDef false "errnoCode" ((PLit (LInt 26))) (ELit (LString "ETXTBSY")))
(DFunDef false "errnoCode" ((PLit (LInt 32))) (ELit (LString "EPIPE")))
(DFunDef false "errnoCode" ((PLit (LInt 36))) (ELit (LString "ENAMETOOLONG")))
(DFunDef false "errnoCode" ((PLit (LInt 40))) (ELit (LString "ELOOP")))
(DFunDef false "errnoCode" (PWild) (ELit (LString "EUNKNOWN")))
(DTypeSig false "errnoText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "errnoText" ((PLit (LInt 1))) (ELit (LString "operation not permitted")))
(DFunDef false "errnoText" ((PLit (LInt 2))) (ELit (LString "no such file or directory")))
(DFunDef false "errnoText" ((PLit (LInt 4))) (ELit (LString "interrupted")))
(DFunDef false "errnoText" ((PLit (LInt 5))) (ELit (LString "input/output error")))
(DFunDef false "errnoText" ((PLit (LInt 7))) (ELit (LString "argument list too long")))
(DFunDef false "errnoText" ((PLit (LInt 8))) (ELit (LString "not an executable format")))
(DFunDef false "errnoText" ((PLit (LInt 9))) (ELit (LString "bad file descriptor")))
(DFunDef false "errnoText" ((PLit (LInt 10))) (ELit (LString "no child processes")))
(DFunDef false "errnoText" ((PLit (LInt 11))) (ELit (LString "resource temporarily unavailable")))
(DFunDef false "errnoText" ((PLit (LInt 12))) (ELit (LString "out of memory")))
(DFunDef false "errnoText" ((PLit (LInt 13))) (ELit (LString "permission denied")))
(DFunDef false "errnoText" ((PLit (LInt 20))) (ELit (LString "not a directory")))
(DFunDef false "errnoText" ((PLit (LInt 21))) (ELit (LString "is a directory")))
(DFunDef false "errnoText" ((PLit (LInt 22))) (ELit (LString "invalid argument")))
(DFunDef false "errnoText" ((PLit (LInt 23))) (ELit (LString "too many open files in the system")))
(DFunDef false "errnoText" ((PLit (LInt 24))) (ELit (LString "too many open files")))
(DFunDef false "errnoText" ((PLit (LInt 26))) (ELit (LString "text file busy")))
(DFunDef false "errnoText" ((PLit (LInt 32))) (ELit (LString "broken pipe")))
(DFunDef false "errnoText" ((PLit (LInt 36))) (ELit (LString "file name too long")))
(DFunDef false "errnoText" ((PLit (LInt 40))) (ELit (LString "too many levels of symbolic links")))
(DFunDef false "errnoText" ((PVar "number")) (EBinOp "++" (EBinOp "++" (ELit (LString "host error ")) (EApp (EVar "$core.display") (EVar "number"))) (ELit (LString ""))))
(DTypeSig false "choice" (TyFun (TyCon "PipeChoice") (TyCon "Int")))
(DFunDef false "choice" ((PCon "Piped")) (ELit (LInt 0)))
(DFunDef false "choice" ((PCon "Null")) (ELit (LInt 1)))
(DFunDef false "choice" ((PCon "Inherit")) (ELit (LInt 2)))
(DFunDef false "choice" ((PCon "ToStdout")) (ELit (LInt 3)))
(DTypeSig false "groupCode" (TyFun (TyCon "GroupChoice") (TyCon "Int")))
(DFunDef false "groupCode" ((PCon "SameGroup")) (ELit (LInt 0)))
(DFunDef false "groupCode" ((PCon "OwnGroup")) (ELit (LInt 1)))
(DTypeSig false "signalCode" (TyFun (TyCon "ProcessSignal") (TyCon "Int")))
(DFunDef false "signalCode" ((PCon "Terminate")) (ELit (LInt 0)))
(DFunDef false "signalCode" ((PCon "Kill")) (ELit (LInt 1)))
(DTypeSig false "rawError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "ProcessError")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 0)) PWild (PVar "msg"))) (EApp (EVar "InvalidSpawn") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 1)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Pipe")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 2)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Fork")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 3)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Chdir")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 4)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "ExecImage")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 5)) (PVar "e") (PVar "msg"))) (EApp (EVar "WaitFailed") (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 6)) (PVar "e") (PVar "msg"))) (EApp (EVar "CloseFailed") (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 7)) PWild (PVar "msg"))) (EApp (EVar "Unsupported") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 8)) PWild PWild)) (EVar "ProcessClosed"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 9)) PWild PWild)) (EVar "StillRunning"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 10)) PWild (PVar "msg"))) (EApp (EVar "Unsupported") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 11)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "LaunchHandshake")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 12)) PWild PWild)) (EVar "LaunchCancelled"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 13)) PWild (PVar "msg"))) (EApp (EVar "InvalidIO") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 14)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "StreamFailed") (EVar "Read")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 15)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "StreamFailed") (EVar "Write")) (EApp (EApp (EVar "hostError") (EVar "e")) (EVar "msg"))))
(DFunDef false "rawError" ((PTuple (PLit (LInt 16)) PWild PWild)) (EVar "SubmissionQueueFull"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 17)) PWild PWild)) (EVar "ProcessBusy"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 18)) PWild (PVar "msg"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Validate")) (EApp (EVar "fromHostText") (EBinOp "++" (EBinOp "++" (ELit (LString "ENOTCAPABLE: ")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))))
(DFunDef false "rawError" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid error code"))))
(DTypeSig false "startResult" (TyFun (TyFun (TyCon "ProcessError") (TyCon "ProcessError")) (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "LaunchTicket") (TyVar "p"))))) (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "startResult" (PWild (PCon "Ok" (PVar "p"))) (EApp (EVar "Ok") (EVar "p")))
(DFunDef false "startResult" ((PVar "named") (PCon "Err" (PTuple (PVar "op") (PVar "err") (PVar "msg") (PCon "None")))) (EApp (EVar "Err") (EApp (EVar "StartRejected") (EApp (EVar "named") (EApp (EVar "rawError") (ETuple (EVar "op") (EVar "err") (EVar "msg")))))))
(DFunDef false "startResult" ((PVar "named") (PCon "Err" (PTuple (PVar "op") (PVar "err") (PVar "msg") (PCon "Some" (PVar "ticket"))))) (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EApp (EVar "named") (EApp (EVar "rawError") (ETuple (EVar "op") (EVar "err") (EVar "msg"))))) (EVar "ticket"))))
(DTypeSig true "launchPaths" (TyFun (TyCon "String") (TyFun (TyCon "SpawnOptions") (TyFun (TyCon "ProcessError") (TyCon "ProcessError")))))
(DFunDef false "launchPaths" (PWild (PVar "opts") (PCon "SpawnFailed" (PCon "Chdir") (PVar "e"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Chdir")) (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EApp (EVar "workDirPath") (EFieldAccess (EVar "opts") "workDir"))))))))
(DFunDef false "launchPaths" ((PVar "program") PWild (PCon "SpawnFailed" (PCon "ExecImage") (PVar "e"))) (EApp (EApp (EVar "SpawnFailed") (EVar "ExecImage")) (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EVar "program")))))))
(DFunDef false "launchPaths" ((PVar "program") PWild (PCon "SpawnFailed" (PCon "Validate") (PVar "e"))) (EApp (EApp (EVar "SpawnFailed") (EVar "Validate")) (ERecordUpdate (EVar "e") ((fa "subject" (EApp (EVar "Some") (EVar "program")))))))
(DFunDef false "launchPaths" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "progressResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchProgress") (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "progressResult" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EApp (EVar "rawError") (EVar "e"))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 0)) (PCon "None") (PCon "None")))) (EApp (EVar "Ok") (EVar "LaunchPending")))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 1)) (PCon "Some" (PVar "p")) (PCon "None")))) (EApp (EVar "Ok") (EApp (EVar "LaunchStarted") (EVar "p"))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 2)) (PCon "None") (PCon "Some" (PVar "e"))))) (EApp (EVar "Ok") (EApp (EVar "LaunchFailed") (EApp (EVar "rawError") (EVar "e")))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 3)) (PCon "None") (PCon "None")))) (EApp (EVar "Ok") (EVar "LaunchAborted")))
(DFunDef false "progressResult" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid launch progress ABI"))))
(DTypeSig true "submit" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchTicket") (TyVar "program")))))))
(DFunDef false "submit" ((PVar "program") (PVar "opts")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "processSubmitRaw") (EVar "program")) (EFieldAccess (EVar "opts") "arguments")) (EApp (EVar "launchDir") (EFieldAccess (EVar "opts") "workDir"))) (EFieldAccess (EVar "opts") "environment")) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdin"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdout"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stderr"))) (EApp (EVar "groupCode") (EFieldAccess (EVar "opts") "group")))))
(DTypeSig true "start" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyCon "Process") (TyVar "program")))))))
(DFunDef false "start" ((PVar "program") (PVar "opts")) (EApp (EApp (EApp (EVar "launch") (EVar "absoluteOnly")) (EVar "program")) (EVar "opts")))
(DTypeSig false "absoluteOnly" (TyCon "Int"))
(DFunDef false "absoluteOnly" () (ELit (LInt 0)))
(DTypeSig false "nameOrAbsolute" (TyCon "Int"))
(DFunDef false "nameOrAbsolute" () (ELit (LInt 2)))
(DTypeSig false "launch" (TyFun (TyCon "Int") (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyCon "Process") (TyVar "program"))))))))
(DFunDef false "launch" ((PVar "reading") (PVar "program") (PVar "opts")) (EApp (EApp (EVar "startResult") (EApp (EApp (EVar "launchPaths") (EVar "program")) (EVar "opts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "processStartRaw") (EVar "program")) (EFieldAccess (EVar "opts") "arguments")) (EApp (EVar "launchDir") (EFieldAccess (EVar "opts") "workDir"))) (EFieldAccess (EVar "opts") "environment")) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdin"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdout"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stderr"))) (EBinOp "+" (EApp (EVar "groupCode") (EFieldAccess (EVar "opts") "group")) (EVar "reading")))))
(DTypeSig true "retryStart" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "retryStart" ((PVar "ticket")) (EApp (EApp (EVar "startResult") (EVar "identity")) (EApp (EVar "processRetryStartRaw") (EVar "ticket"))))
(DTypeSig true "checkStart" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchProgress") (TyApp (TyCon "Process") (TyVar "p")))))))
(DFunDef false "checkStart" ((PVar "ticket")) (EApp (EVar "progressResult") (EApp (EVar "processCheckStartRaw") (EVar "ticket"))))
(DTypeSig true "abortStart" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchProgress") (TyApp (TyCon "Process") (TyVar "p")))))))
(DFunDef false "abortStart" ((PVar "ticket")) (EApp (EVar "progressResult") (EApp (EVar "processAbortStartRaw") (EVar "ticket"))))
(DTypeSig false "exitStatus" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Bool")) (TyCon "ExitStatus")))
(DFunDef false "exitStatus" ((PTuple (PLit (LInt 0)) (PVar "code") PWild)) (EApp (EVar "Exited") (EVar "code")))
(DFunDef false "exitStatus" ((PTuple (PLit (LInt 1)) (PVar "sig") (PVar "core"))) (EApp (EApp (EVar "Signalled") (EVar "sig")) (EVar "core")))
(DFunDef false "exitStatus" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid exit status ABI"))))
(DTypeSig true "pollExit" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "ExitStatus"))))))
(DFunDef false "pollExit" ((PVar "p")) (EMatch (EApp (EVar "processPollExitRaw") (EVar "p")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "rawError") (EVar "e")))) (arm (PCon "Ok" (PVar "status")) () (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "exitStatus")) (EVar "status"))))))
(DTypeSig true "closeStdin" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit")))))
(DFunDef false "closeStdin" ((PVar "p")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EVar "processCloseStdinRaw") (EVar "p"))))
(DTypeSig true "signal" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "ProcessSignal") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit"))))))
(DFunDef false "signal" ((PVar "p") (PVar "which")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EVar "processSignalRaw") (EVar "p")) (EApp (EVar "signalCode") (EVar "which")))))
(DTypeSig true "dispose" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit")))))
(DFunDef false "dispose" ((PVar "p")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EVar "processDisposeRaw") (EVar "p"))))
(DTypeSig true "outputStreamCode" (TyFun (TyCon "OutputStream") (TyCon "Int")))
(DFunDef false "outputStreamCode" ((PCon "ChildStdout")) (ELit (LInt 1)))
(DFunDef false "outputStreamCode" ((PCon "ChildStderr")) (ELit (LInt 2)))
(DTypeSig true "tryRead" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "Bytes"))))))))
(DFunDef false "tryRead" ((PVar "p") (PVar "stream") (PVar "limit")) (EMatch (EApp (EApp (EApp (EVar "processTryReadRaw") (EVar "p")) (EApp (EVar "outputStreamCode") (EVar "stream"))) (EVar "limit")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "rawError") (EVar "e")))) (arm (PCon "Ok" (PVar "block")) () (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "adoptByteBlockUnsafe")) (EVar "block"))))))
(DTypeSig true "tryWrite" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "tryWrite" ((PVar "p") (PVar "bytes") (PVar "offset") (PVar "count")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EApp (EApp (EVar "processTryWriteRaw") (EVar "p")) (EApp (EVar "lendByteBlockUnsafe") (EVar "bytes"))) (EVar "offset")) (EDictApp "count"))))
(DTypeSig true "streamFd" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))))))
(DFunDef false "streamFd" ((PVar "p") (PVar "stream")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EVar "processStreamFdRaw") (EVar "p")) (EApp (EVar "pipeStream") (EVar "stream")))))
(DTypeSig false "pipeStream" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "pipeStream" ((PLit (LInt 3))) (ELit (LInt 4)))
(DFunDef false "pipeStream" ((PVar "n")) (EVar "n"))
(DTypeSig true "exitFd" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int")))))
(DFunDef false "exitFd" ((PVar "p")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EVar "processStreamFdRaw") (EVar "p")) (ELit (LInt 3)))))
(DTypeSig true "pid" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int")))))
(DFunDef false "pid" ((PVar "p")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EVar "processPidRaw") (EVar "p"))))
(DData Public "RunOptions" () ((variant "RunOptions" (ConNamed (field "arguments" (TyApp (TyCon "List") (TyCon "String"))) (field "workDir" (TyCon "WorkDir")) (field "environment" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "input" (TyApp (TyCon "Option") (TyCon "Bytes"))) (field "timeoutMs" (TyApp (TyCon "Option") (TyCon "Int"))) (field "outputLimit" (TyApp (TyCon "Option") (TyCon "Int"))) (field "mergeStderr" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "RunOptions")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "RunOptions" ((rf "arguments" (PVar "$der$a0")) (rf "workDir" (PVar "$der$a1")) (rf "environment" (PVar "$der$a2")) (rf "input" (PVar "$der$a3")) (rf "timeoutMs" (PVar "$der$a4")) (rf "outputLimit" (PVar "$der$a5")) (rf "mergeStderr" (PVar "$der$a6"))) false) (PRec "RunOptions" ((rf "arguments" (PVar "$der$b0")) (rf "workDir" (PVar "$der$b1")) (rf "environment" (PVar "$der$b2")) (rf "input" (PVar "$der$b3")) (rf "timeoutMs" (PVar "$der$b4")) (rf "outputLimit" (PVar "$der$b5")) (rf "mergeStderr" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "RunOptions")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "RunOptions" ((rf "arguments" (PVar "$der$a0")) (rf "workDir" (PVar "$der$a1")) (rf "environment" (PVar "$der$a2")) (rf "input" (PVar "$der$a3")) (rf "timeoutMs" (PVar "$der$a4")) (rf "outputLimit" (PVar "$der$a5")) (rf "mergeStderr" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RunOptions {")) (ELit (LString " arguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", workDir = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", environment = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", input = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", timeoutMs = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", outputLimit = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", mergeStderr = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DTypeSig true "runOptions" (TyCon "RunOptions"))
(DFunDef false "runOptions" () (ERecordCreate "RunOptions" ((fa "arguments" (EListLit)) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "input" (EVar "None")) (fa "timeoutMs" (EVar "None")) (fa "outputLimit" (EVar "None")) (fa "mergeStderr" (EVar "False")))))
(DTypeSig true "inheritOptions" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "RunOptions"))))
(DFunDef false "inheritOptions" (PWild) (ERecordUpdate (EVar "runOptions") ((fa "workDir" (EApp (EVar "ownDir") (ELit LUnit))) (fa "environment" (EApp (EVar "environment") (ELit LUnit))))))
(DData Public "RunEnd" () ((variant "Ended" (ConPos (TyCon "ExitStatus"))) (variant "TimedOut" (ConPos (TyCon "ExitStatus"))) (variant "OutputLimited" (ConPos (TyCon "ExitStatus")))) ())
(DImpl true "Eq" ((TyCon "RunEnd")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Ended" (PVar "$der$a0")) (PCon "Ended" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TimedOut" (PVar "$der$a0")) (PCon "TimedOut" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OutputLimited" (PVar "$der$a0")) (PCon "OutputLimited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "RunEnd")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Ended" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Ended ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TimedOut" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TimedOut ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OutputLimited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OutputLimited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "RunResult" ("text") ((variant "RunResult" (ConNamed (field "outcome" (TyCon "RunEnd")) (field "out" (TyVar "text")) (field "err" (TyVar "text"))))) ())
(DImpl true "Eq" ((TyApp (TyCon "RunResult") (TyVar "text"))) ((req "Eq" ((TyVar "text")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "RunResult" ((rf "outcome" (PVar "$der$a0")) (rf "out" (PVar "$der$a1")) (rf "err" (PVar "$der$a2"))) false) (PRec "RunResult" ((rf "outcome" (PVar "$der$b0")) (rf "out" (PVar "$der$b1")) (rf "err" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyApp (TyCon "RunResult") (TyVar "text"))) ((req "Debug" ((TyVar "text")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "RunResult" ((rf "outcome" (PVar "$der$a0")) (rf "out" (PVar "$der$a1")) (rf "err" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RunResult {")) (ELit (LString " outcome = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", out = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", err = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Private "Watch" () ((variant "Watch" (ConNamed (field "outChunks" (TyApp (TyCon "List") (TyCon "Bytes"))) (field "errChunks" (TyApp (TyCon "List") (TyCon "Bytes"))) (field "outOpen" (TyCon "Bool")) (field "errOpen" (TyCon "Bool")) (field "outLeft" (TyApp (TyCon "Option") (TyCon "Int"))) (field "errLeft" (TyApp (TyCon "Option") (TyCon "Int"))) (field "overflowed" (TyCon "Bool")) (field "cutOff" (TyCon "Bool")) (field "status" (TyApp (TyCon "Option") (TyCon "ExitStatus"))) (field "pending" (TyApp (TyCon "Option") (TyTuple (TyCon "Bytes") (TyCon "Int")))) (field "stopAt" (TyApp (TyCon "Option") (TyCon "Float"))) (field "killed" (TyCon "Bool")) (field "idle" (TyCon "Int"))))) ())
(DTypeSig false "graceSec" (TyCon "Float"))
(DFunDef false "graceSec" () (ELit (LFloat 0.2)))
(DTypeSig false "sliceMs" (TyCon "Int"))
(DFunDef false "sliceMs" () (ELit (LInt 20)))
(DTypeSig false "readRounds" (TyCon "Int"))
(DFunDef false "readRounds" () (ELit (LInt 16)))
(DTypeSig false "pipedOptions" (TyFun (TyCon "RunOptions") (TyCon "SpawnOptions")))
(DFunDef false "pipedOptions" ((PVar "opts")) (ERecordCreate "SpawnOptions" ((fa "arguments" (EFieldAccess (EVar "opts") "arguments")) (fa "workDir" (EFieldAccess (EVar "opts") "workDir")) (fa "environment" (EFieldAccess (EVar "opts") "environment")) (fa "stdin" (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "opts") "input")) (EVar "Piped") (EVar "Null"))) (fa "stdout" (EVar "Piped")) (fa "stderr" (EIf (EFieldAccess (EVar "opts") "mergeStderr") (EVar "ToStdout") (EVar "Piped"))) (fa "group" (EVar "OwnGroup")))))
(DTypeSig false "attachedOptions" (TyFun (TyCon "RunOptions") (TyCon "SpawnOptions")))
(DFunDef false "attachedOptions" ((PVar "opts")) (ERecordCreate "SpawnOptions" ((fa "arguments" (EFieldAccess (EVar "opts") "arguments")) (fa "workDir" (EFieldAccess (EVar "opts") "workDir")) (fa "environment" (EFieldAccess (EVar "opts") "environment")) (fa "stdin" (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "opts") "input")) (EVar "Piped") (EVar "Inherit"))) (fa "stdout" (EVar "Inherit")) (fa "stderr" (EIf (EFieldAccess (EVar "opts") "mergeStderr") (EVar "ToStdout") (EVar "Inherit"))) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "keep" (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyApp (TyCon "List") (TyCon "Bytes"))))))
(DFunDef false "keep" (PWild (PVar "bytes") (PVar "chunks")) (EBinOp "::" (EVar "bytes") (EVar "chunks")))
(DTypeSig false "handOn" (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyEffect () (Some "e") (TyCon "Unit")))) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes"))))))))
(DFunDef false "handOn" ((PVar "onOutput") (PVar "stream") (PVar "bytes") (PVar "chunks")) (EBlock (DoExpr (EApp (EApp (EVar "onOutput") (EVar "stream")) (EVar "bytes"))) (DoExpr (EVar "chunks"))))
(DData Private "Drained" () ((variant "Drained" (ConNamed (field "chunks" (TyApp (TyCon "List") (TyCon "Bytes"))) (field "open" (TyCon "Bool")) (field "left" (TyApp (TyCon "Option") (TyCon "Int"))) (field "over" (TyCon "Bool"))))) ())
(DTypeSig false "drain" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Drained") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Drained"))))))))
(DFunDef false "drain" ((PVar "child") (PVar "sink") (PVar "stream") (PVar "d0")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0)) (PVar "d")) (EApp (EVar "Ok") (EVar "d"))) (clause ((PVar "n") (PVar "d")) (EMatch (EApp (EApp (EApp (EVar "tryRead") (EVar "child")) (EVar "stream")) (ELit (LInt 65536))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "d"))) (arm (PCon "Ok" (PCon "Some" (PVar "bytes"))) () (EIf (EApp (EVar "B.isEmpty") (EVar "bytes")) (EApp (EVar "Ok") (ERecordUpdate (EVar "d") ((fa "open" (EVar "False"))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "taken") (EVar "sink")) (EVar "stream")) (EVar "bytes")) (EVar "d"))))))))) (EApp (EApp (EVar "go") (EVar "readRounds")) (EVar "d0"))))
(DTypeSig false "taken" (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyCon "Drained") (TyEffect () (Some "e") (TyCon "Drained")))))))
(DFunDef false "taken" ((PVar "sink") (PVar "stream") (PVar "bytes") (PVar "d")) (EMatch (EFieldAccess (EVar "d") "left") (arm (PCon "None") () (ERecordUpdate (EVar "d") ((fa "chunks" (EApp (EApp (EApp (EVar "sink") (EVar "stream")) (EVar "bytes")) (EFieldAccess (EVar "d") "chunks")))))) (arm (PCon "Some" (PVar "n")) () (EBlock (DoLet false false (PVar "room") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EVar "n"))) (DoExpr (EIf (EBinOp "<=" (EApp (EVar "B.length") (EVar "bytes")) (EVar "room")) (ERecordUpdate (EVar "d") ((fa "chunks" (EApp (EApp (EApp (EVar "sink") (EVar "stream")) (EVar "bytes")) (EFieldAccess (EVar "d") "chunks"))) (fa "left" (EApp (EVar "Some") (EBinOp "-" (EVar "room") (EApp (EVar "B.length") (EVar "bytes"))))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EApp (EVar "B.sliceClamped") (ELit (LInt 0))) (EVar "room")) (EVar "bytes"))) (DoLet false false (PVar "chunks") (EIf (EApp (EVar "B.isEmpty") (EVar "kept")) (EFieldAccess (EVar "d") "chunks") (EApp (EApp (EApp (EVar "sink") (EVar "stream")) (EVar "kept")) (EFieldAccess (EVar "d") "chunks")))) (DoExpr (ERecordUpdate (EVar "d") ((fa "chunks" (EVar "chunks")) (fa "left" (EApp (EVar "Some") (ELit (LInt 0)))) (fa "over" (EVar "True"))))))))))))
(DTypeSig false "pump" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch")))))))
(DFunDef false "pump" ((PVar "child") (PVar "sink") (PVar "w")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pumpOut") (EVar "child")) (EVar "sink")) (EVar "w"))) (ELam ((PVar "w1")) (EApp (EApp (EApp (EVar "pumpErr") (EVar "child")) (EVar "sink")) (EVar "w1")))))
(DTypeSig false "pumpOut" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch")))))))
(DFunDef false "pumpOut" ((PVar "child") (PVar "sink") (PVar "w")) (EIf (EFieldAccess (EVar "w") "outOpen") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ERecordUpdate (EVar "w") ((fa "outChunks" (EFieldAccess (EVar "d") "chunks")) (fa "outOpen" (EFieldAccess (EVar "d") "open")) (fa "outLeft" (EFieldAccess (EVar "d") "left")) (fa "overflowed" (EBinOp "||" (EFieldAccess (EVar "w") "overflowed") (EFieldAccess (EVar "d") "over"))))))) (EApp (EApp (EApp (EApp (EVar "drain") (EVar "child")) (EVar "sink")) (EVar "ChildStdout")) (ERecordCreate "Drained" ((fa "chunks" (EFieldAccess (EVar "w") "outChunks")) (fa "open" (EVar "True")) (fa "left" (EFieldAccess (EVar "w") "outLeft")) (fa "over" (EVar "False")))))) (EApp (EVar "Ok") (EVar "w"))))
(DTypeSig false "pumpErr" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch")))))))
(DFunDef false "pumpErr" ((PVar "child") (PVar "sink") (PVar "w")) (EIf (EFieldAccess (EVar "w") "errOpen") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ERecordUpdate (EVar "w") ((fa "errChunks" (EFieldAccess (EVar "d") "chunks")) (fa "errOpen" (EFieldAccess (EVar "d") "open")) (fa "errLeft" (EFieldAccess (EVar "d") "left")) (fa "overflowed" (EBinOp "||" (EFieldAccess (EVar "w") "overflowed") (EFieldAccess (EVar "d") "over"))))))) (EApp (EApp (EApp (EApp (EVar "drain") (EVar "child")) (EVar "sink")) (EVar "ChildStderr")) (ERecordCreate "Drained" ((fa "chunks" (EFieldAccess (EVar "w") "errChunks")) (fa "open" (EVar "True")) (fa "left" (EFieldAccess (EVar "w") "errLeft")) (fa "over" (EVar "False")))))) (EApp (EVar "Ok") (EVar "w"))))
(DTypeSig false "feed" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch"))))))
(DFunDef false "feed" ((PVar "child") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "pending") (arm (PCon "None") () (EApp (EVar "Ok") (EVar "w"))) (arm (PCon "Some" (PTuple (PVar "bytes") (PVar "offset"))) () (EIf (EBinOp "||" (EApp (EVar "isSome") (EFieldAccess (EVar "w") "status")) (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes")))) (EApp (EApp (EVar "endInput") (EVar "child")) (EVar "w")) (EMatch (EApp (EApp (EApp (EApp (EVar "tryWrite") (EVar "child")) (EVar "bytes")) (EVar "offset")) (EApp (EApp (EMethodRef "min") (ELit (LInt 65536))) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset")))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EVar "Ok") (ERecordUpdate (EVar "w") ((fa "pending" (EApp (EVar "Some") (ETuple (EVar "bytes") (EBinOp "+" (EVar "offset") (EVar "n"))))))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Ok") (EVar "w"))) (arm (PCon "Err" (PCon "StreamFailed" (PCon "Write") PWild)) () (EApp (EApp (EVar "endInput") (EVar "child")) (EVar "w"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))))))))
(DTypeSig false "endInput" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch"))))))
(DFunDef false "endInput" ((PVar "child") (PVar "w")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (ERecordUpdate (EVar "w") ((fa "pending" (EVar "None")))))) (EApp (EVar "closeStdin") (EVar "child"))))
(DTypeSig false "reap" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch"))))))
(DFunDef false "reap" ((PVar "child") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "status") (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EVar "w"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "status")) (ERecordUpdate (EVar "w") ((fa "status" (EVar "status")))))) (EApp (EVar "pollExit") (EVar "child"))))))
(DTypeSig false "enforce" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) None (TyCon "Watch")))))))
(DFunDef false "enforce" ((PVar "child") (PVar "limit") (PVar "now") (PVar "w")) (EMatch (ETuple (EFieldAccess (EVar "w") "stopAt") (EVar "limit")) (arm (PTuple (PCon "None") PWild) () (EIf (EBinOp "||" (EFieldAccess (EVar "w") "overflowed") (EApp (EApp (EVar "pastDeadline") (EVar "limit")) (EVar "now"))) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EFieldAccess (EVar "w") "status")) (EApp (EApp (EVar "bestEffort") (ELit (LString "a child that just exited has nothing to stop"))) (EApp (EApp (EVar "signal") (EVar "child")) (EVar "Terminate"))) (ELit LUnit))) (DoExpr (ERecordUpdate (EVar "w") ((fa "stopAt" (EApp (EVar "Some") (EVar "now"))) (fa "cutOff" (EFieldAccess (EVar "w") "overflowed")))))) (EVar "w"))) (arm (PTuple (PCon "Some" (PVar "t")) PWild) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "w") "killed")) (EApp (EVar "isNone") (EFieldAccess (EVar "w") "status"))) (EBinOp ">=" (EVar "now") (EBinOp "+" (EVar "t") (EVar "graceSec")))) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a child that just exited has nothing to kill"))) (EApp (EApp (EVar "signal") (EVar "child")) (EVar "Kill")))) (DoExpr (ERecordUpdate (EVar "w") ((fa "killed" (EVar "True")))))) (EVar "w")))))
(DTypeSig false "pastDeadline" (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Float") (TyCon "Bool"))))
(DFunDef false "pastDeadline" ((PCon "Some" (PVar "deadline")) (PVar "now")) (EBinOp ">=" (EVar "now") (EVar "deadline")))
(DFunDef false "pastDeadline" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "finished" (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyApp (TyCon "Option") (TyCon "ExitStatus")))))
(DFunDef false "finished" ((PVar "now") (PVar "w")) (EIf (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "w") "outOpen")) (EApp (EVar "not") (EFieldAccess (EVar "w") "errOpen"))) (EApp (EApp (EVar "graceOver") (EVar "now")) (EVar "w"))) (EFieldAccess (EVar "w") "status") (EVar "None")))
(DTypeSig false "graceOver" (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyCon "Bool"))))
(DFunDef false "graceOver" ((PVar "now") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "stopAt") (arm (PCon "Some" (PVar "t")) () (EBinOp ">=" (EVar "now") (EBinOp "+" (EVar "t") (EVar "graceSec")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "untilClock" (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "untilClock" ((PVar "limit") (PVar "now") (PVar "w")) (EMatch (ETuple (EFieldAccess (EVar "w") "stopAt") (EVar "limit")) (arm (PTuple (PCon "None") (PCon "Some" (PVar "deadline"))) () (EApp (EVar "Some") (EApp (EVar "ceilMs") (EBinOp "-" (EVar "deadline") (EVar "now"))))) (arm (PTuple (PCon "Some" (PVar "t")) PWild) () (EIf (EFieldAccess (EVar "w") "killed") (EVar "None") (EApp (EVar "Some") (EApp (EVar "ceilMs") (EBinOp "-" (EBinOp "+" (EVar "t") (EVar "graceSec")) (EVar "now")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "ceilMs" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "ceilMs" ((PVar "sec")) (EBinOp "+" (EApp (EVar "floatToInt") (EApp (EApp (EMethodRef "min") (ELit (LFloat 86400000.0))) (EBinOp "*" (EVar "sec") (ELit (LFloat 1000.0))))) (ELit (LInt 1))))
(DTypeSig false "interests" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Watch") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "interests" ((PTuple (PVar "fin") (PVar "fout") (PVar "ferr") (PVar "fexit")) (PVar "w")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EFieldAccess (EVar "w") "outOpen") (EListLit (ETuple (EVar "fout") (ELit (LInt 1)))) (EListLit)) (EIf (EFieldAccess (EVar "w") "errOpen") (EListLit (ETuple (EVar "ferr") (ELit (LInt 1)))) (EListLit))) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "w") "pending")) (EListLit (ETuple (EVar "fin") (ELit (LInt 2)))) (EListLit))) (EIf (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "w") "status")) (EBinOp ">=" (EVar "fexit") (ELit (LInt 0)))) (EListLit (ETuple (EVar "fexit") (ELit (LInt 1)))) (EListLit))))
(DTypeSig false "nap" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Float") (TyFun (TyCon "Watch") (TyEffect ("Clock") None (TyCon "Watch")))))))
(DFunDef false "nap" ((PVar "fds") (PVar "limit") (PVar "now") (PVar "w")) (EBlock (DoLet false false (PVar "due") (EMatch (EApp (EApp (EApp (EVar "untilClock") (EVar "limit")) (EVar "now")) (EVar "w")) (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EMethodRef "min") (EVar "sliceMs")) (EVar "ms")))) (arm (PCon "None") () (EVar "sliceMs")))) (DoExpr (EMatch (EApp (EApp (EVar "interests") (EVar "fds")) (EVar "w")) (arm (PList) () (EBlock (DoExpr (EApp (EVar "sleepMs") (EApp (EApp (EVar "idleMs") (EFieldAccess (EVar "w") "idle")) (EVar "due")))) (DoExpr (ERecordUpdate (EVar "w") ((fa "idle" (EBinOp "+" (EFieldAccess (EVar "w") "idle") (ELit (LInt 1))))))))) (arm (PVar "wanted") () (EBlock (DoLet false false (PVar "fdArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "wanted")))) (DoLet false false (PVar "wantArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "wanted")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ioPoll") (EVar "fdArray")) (EVar "wantArray")) (EVar "due")) (arm (PCon "Ok" PWild) () (ERecordUpdate (EVar "w") ((fa "idle" (ELit (LInt 0)))))) (arm (PCon "Err" PWild) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 1)))) (DoExpr (ERecordUpdate (EVar "w") ((fa "idle" (ELit (LInt 0))))))))))))))))
(DTypeSig false "idleMs" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "idleMs" ((PVar "idle") (PVar "due")) (EIf (EBinOp "<" (EVar "idle") (ELit (LInt 40))) (ELit (LInt 0)) (EIf (EBinOp "<" (EVar "idle") (ELit (LInt 60))) (ELit (LInt 1)) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "min") (EVar "due")) (ELit (LInt 5))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "look" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p"))) (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Watch")))))))
(DFunDef false "look" ((PVar "child") (PVar "sink") (PVar "w")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pump") (EVar "child")) (EVar "sink")) (EVar "w"))) (ELam ((PVar "w1")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "feed") (EVar "child")) (EVar "w1"))) (ELam ((PVar "w2")) (EApp (EApp (EVar "reap") (EVar "child")) (EVar "w2")))))))
(DTypeSig false "supervise" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Float")) (TyFun (TyCon "Watch") (TyEffect ((atom "Exec" (name "p")) "Clock") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyTuple (TyCon "ExitStatus") (TyCon "Watch"))))))))))
(DFunDef false "supervise" ((PVar "child") (PVar "sink") (PVar "fds") (PVar "limit") (PVar "w0")) (ELetGroup ((lgb "go" (clause ((PVar "w")) (EMatch (EApp (EApp (EApp (EVar "look") (EVar "child")) (EVar "sink")) (EVar "w")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "w1")) () (EBlock (DoLet false false (PVar "now") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "finished") (EVar "now")) (EVar "w1")) (arm (PCon "Some" (PVar "status")) () (EApp (EVar "Ok") (ETuple (EVar "status") (EVar "w1")))) (arm (PCon "None") () (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "nap") (EVar "fds")) (EVar "limit")) (EVar "now")) (EApp (EApp (EApp (EApp (EVar "enforce") (EVar "child")) (EVar "limit")) (EVar "now")) (EVar "w1"))))))))))))) (EApp (EVar "go") (EVar "w0"))))
(DTypeSig false "awaitExit" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p")) "Clock") None (TyCon "Unit")))))
(DFunDef false "awaitExit" (PWild (PLit (LInt 0))) (ELit LUnit))
(DFunDef false "awaitExit" ((PVar "child") (PVar "n")) (EMatch (EApp (EVar "pollExit") (EVar "child")) (arm (PCon "Ok" (PCon "None")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "awaitExit") (EVar "child")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "abandon" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p")) "Clock") None (TyCon "Unit"))))
(DFunDef false "abandon" ((PVar "child")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a child that already exited has nothing to kill"))) (EApp (EApp (EVar "signal") (EVar "child")) (EVar "Kill")))) (DoExpr (EApp (EApp (EVar "awaitExit") (EVar "child")) (ELit (LInt 500)))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the handle is released when the child has exited"))) (EApp (EVar "dispose") (EVar "child"))))))
(DTypeSig false "cancelLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p")) "Clock") None (TyCon "Unit")))))
(DFunDef false "cancelLaunch" (PWild (PLit (LInt 0))) (ELit LUnit))
(DFunDef false "cancelLaunch" ((PVar "ticket") (PVar "n")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchPending")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "cancelLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm (PCon "Ok" (PCon "LaunchStarted" (PVar "child"))) () (EApp (EVar "abandon") (EVar "child"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "watchOf" (TyFun (TyCon "SpawnOptions") (TyFun (TyApp (TyCon "Option") (TyCon "Bytes")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Watch")))))
(DFunDef false "watchOf" ((PVar "spawn") (PVar "input") (PVar "outputLimit")) (ERecordCreate "Watch" ((fa "outChunks" (EListLit)) (fa "errChunks" (EListLit)) (fa "outOpen" (EBinOp "==" (EFieldAccess (EVar "spawn") "stdout") (EVar "Piped"))) (fa "errOpen" (EBinOp "==" (EFieldAccess (EVar "spawn") "stderr") (EVar "Piped"))) (fa "outLeft" (EVar "outputLimit")) (fa "errLeft" (EVar "outputLimit")) (fa "overflowed" (EVar "False")) (fa "cutOff" (EVar "False")) (fa "status" (EVar "None")) (fa "pending" (EApp (EApp (EMethodRef "map") (ELam ((PVar "bytes")) (ETuple (EVar "bytes") (ELit (LInt 0))))) (EVar "input"))) (fa "stopAt" (EVar "None")) (fa "killed" (EVar "False")) (fa "idle" (ELit (LInt 0))))))
(DTypeSig false "drive" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "SpawnOptions") (TyFun (TyCon "RunOptions") (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyEffect ((atom "Exec" (name "p")) "Clock") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyTuple (TyCon "RunEnd") (TyCon "Watch")))))))))
(DFunDef false "drive" ((PVar "child") (PVar "spawn") (PVar "opts") (PVar "sink")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "limit") (EApp (EApp (EMethodRef "map") (ELam ((PVar "ms")) (EBinOp "+" (EVar "t0") (EBinOp "/" (EApp (EVar "intToFloat") (EVar "ms")) (ELit (LFloat 1000.0)))))) (EFieldAccess (EVar "opts") "timeoutMs"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "streamFds") (EVar "child")) (EVar "spawn"))) (ELam ((PVar "fds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "supervise") (EVar "child")) (EVar "sink")) (EVar "fds")) (EVar "limit")) (EApp (EApp (EApp (EVar "watchOf") (EVar "spawn")) (EFieldAccess (EVar "opts") "input")) (EFieldAccess (EVar "opts") "outputLimit")))) (ELam ((PVar "ended")) (ELet false (PTuple (PVar "status") (PVar "w")) (EVar "ended") (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "runEnd") (EVar "status")) (EVar "w")) (EVar "w")))))))))))
(DTypeSig false "runEnd" (TyFun (TyCon "ExitStatus") (TyFun (TyCon "Watch") (TyCon "RunEnd"))))
(DFunDef false "runEnd" ((PVar "status") (PVar "w")) (EIf (EFieldAccess (EVar "w") "cutOff") (EApp (EVar "OutputLimited") (EVar "status")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "w") "stopAt")) (EApp (EVar "TimedOut") (EVar "status")) (EIf (EVar "otherwise") (EApp (EVar "Ended") (EVar "status")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "runWith" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyFun (TyCon "RunOptions") (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Bytes")))))) (TyEffect ((atom "Exec" (name "program")) "Clock") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyTuple (TyCon "RunEnd") (TyCon "Watch")))))))))
(DFunDef false "runWith" ((PVar "program") (PVar "spawn") (PVar "opts") (PVar "sink")) (EMatch (EApp (EApp (EApp (EVar "launch") (EVar "nameOrAbsolute")) (EVar "program")) (EVar "spawn")) (arm (PCon "Err" (PCon "StartRejected" (PVar "e"))) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Err" (PCon "StartCleanupPending" (PVar "e") (PVar "ticket"))) () (EBlock (DoExpr (EApp (EApp (EVar "cancelLaunch") (EVar "ticket")) (ELit (LInt 1000)))) (DoExpr (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "child")) () (EMatch (EApp (EApp (EApp (EApp (EVar "drive") (EVar "child")) (EVar "spawn")) (EVar "opts")) (EVar "sink")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoExpr (EApp (EVar "abandon") (EVar "child"))) (DoExpr (EApp (EVar "Err") (EVar "e"))))) (arm (PCon "Ok" (PVar "result")) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "result"))) (EApp (EVar "dispose") (EVar "child"))))))))
(DTypeSig false "streamFds" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "streamFds" ((PVar "child") (PVar "spawn")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pipedFd") (EVar "child")) (EFieldAccess (EVar "spawn") "stdin")) (ELit (LInt 0)))) (ELam ((PVar "fin")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pipedFd") (EVar "child")) (EFieldAccess (EVar "spawn") "stdout")) (ELit (LInt 1)))) (ELam ((PVar "fout")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "pipedFd") (EVar "child")) (EFieldAccess (EVar "spawn") "stderr")) (ELit (LInt 2)))) (ELam ((PVar "ferr")) (EApp (EVar "Ok") (ETuple (EVar "fin") (EVar "fout") (EVar "ferr") (EApp (EApp (EVar "resultOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "exitFd") (EVar "child"))))))))))))
(DTypeSig false "pipedFd" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "PipeChoice") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int")))))))
(DFunDef false "pipedFd" ((PVar "child") (PCon "Piped") (PVar "stream")) (EApp (EApp (EVar "streamFd") (EVar "child")) (EVar "stream")))
(DFunDef false "pipedFd" (PWild PWild PWild) (EApp (EVar "Ok") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DTypeSig true "runBytes" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyEffect ((atom "Exec" (name "program")) "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "RunResult") (TyCon "Bytes")))))))
(DFunDef false "runBytes" ((PVar "program") (PVar "opts")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "outcome") (PVar "w"))) (ERecordCreate "RunResult" ((fa "outcome" (EVar "outcome")) (fa "out" (EApp (EVar "B.concat") (EApp (EVar "reverse") (EFieldAccess (EVar "w") "outChunks")))) (fa "err" (EApp (EVar "B.concat") (EApp (EVar "reverse") (EFieldAccess (EVar "w") "errChunks")))))))) (EApp (EApp (EApp (EApp (EVar "runWith") (EVar "program")) (EApp (EVar "pipedOptions") (EVar "opts"))) (EVar "opts")) (EVar "keep"))))
(DTypeSig true "runStreaming" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyFun (TyFun (TyCon "OutputStream") (TyFun (TyCon "Bytes") (TyEffect () (Some "e") (TyCon "Unit")))) (TyEffect ((atom "Exec" (name "program")) "Clock") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "RunEnd")))))))
(DFunDef false "runStreaming" ((PVar "program") (PVar "opts") (PVar "onOutput")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "runWith") (EVar "program")) (EApp (EVar "pipedOptions") (EVar "opts"))) (EVar "opts")) (EApp (EVar "handOn") (EVar "onOutput")))))
(DTypeSig true "run" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyEffect ((atom "Exec" (name "program")) "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "RunResult") (TyCon "String")))))))
(DFunDef false "run" ((PVar "program") (PVar "opts")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ERecordCreate "RunResult" ((fa "outcome" (EFieldAccess (EVar "r") "outcome")) (fa "out" (EApp (EVar "B.decodeUtf8Lossy") (EFieldAccess (EVar "r") "out"))) (fa "err" (EApp (EVar "B.decodeUtf8Lossy") (EFieldAccess (EVar "r") "err"))))))) (EApp (EApp (EVar "runBytes") (EVar "program")) (EVar "opts"))))
(DTypeSig true "runAttached" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "RunOptions") (TyEffect ((atom "Exec" (name "program")) "Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "RunEnd"))))))
(DFunDef false "runAttached" ((PVar "program") (PVar "opts")) (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "opts") "outputLimit")) (EApp (EVar "Err") (EApp (EVar "InvalidSpawn") (ELit (LString "runAttached reads no output, so it takes no outputLimit; use run or runStreaming")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "runWith") (EVar "program")) (EApp (EVar "attachedOptions") (EVar "opts"))) (EVar "opts")) (EVar "keep")))))
(DUse false (UseGroup ("test") ((mem "expectTrue" false))))
(DTest false "launch progress decodes pending, failed, and aborted shapes" (EBlock (DoLet false false (PVar "pending") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 0)) (EVar "None") (EVar "None"))))) (DoLet false false (PVar "failed") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 2)) (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 12)) (ELit (LInt 0)) (ELit (LString "cancelled")))))))) (DoLet false false (PVar "aborted") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 3)) (EVar "None") (EVar "None"))))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "pending") (EVar "failed") (EVar "aborted")) (arm (PTuple (PCon "Ok" (PCon "LaunchPending")) (PCon "Ok" (PCon "LaunchFailed" (PCon "LaunchCancelled"))) (PCon "Ok" (PCon "LaunchAborted"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "stream errors preserve operation and busy state" (EApp (EVar "expectTrue") (EMatch (ETuple (EApp (EVar "rawError") (ETuple (ELit (LInt 13)) (ELit (LInt 0)) (ELit (LString "bad")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 14)) (ELit (LInt 5)) (ELit (LString "read")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 15)) (ELit (LInt 32)) (ELit (LString "write")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 17)) (ELit (LInt 0)) (ELit (LString "busy"))))) (arm (PTuple (PCon "InvalidIO" (PLit (LString "bad"))) (PCon "StreamFailed" (PCon "Read") (PVar "readError")) (PCon "StreamFailed" (PCon "Write") (PVar "writeError")) (PCon "ProcessBusy")) () (EBinOp "==" (ETuple (EFieldAccess (EVar "readError") "code") (EFieldAccess (EVar "writeError") "code")) (ETuple (ELit (LString "EIO")) (ELit (LString "EPIPE"))))) (arm PWild () (EVar "False")))))
