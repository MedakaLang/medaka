# META
source_lines=421
stages=DESUGAR,MARK
# SOURCE
{- | Child processes: starting a program, exchanging bytes with it, and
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
   them, and on another platform they answer `Unsupported`. -}

import bytes.{Bytes, adoptByteBlockUnsafe, lendByteBlockUnsafe}

-- # Spawn options

{- | What one of the child's standard streams is connected to: `Piped` for a
   pipe this program reads or writes, `Null` for the null device. -}
public export data PipeChoice = Piped | Null deriving (Eq, Debug)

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

{- | How to start a child.

   `argv` holds the arguments after the program name. `cwd` is the child's
   working directory, an absolute path. `env` is its whole environment, so
   an empty list starts it with no variables. `stdin`, `stdout` and `stderr`
   choose each stream's connection, and `group` its process group.

   The options are refused with `InvalidSpawn` when the program or `cwd` is
   not an absolute path, when any string holds a NUL character, when there
   are more than 256 arguments or 256 variables, or when the strings
   together come to 64 KiB or more. -}
public export data SpawnOptions = SpawnOptions {
  argv : List String,
  cwd : String,
  env : List (String, String),
  stdin : PipeChoice,
  stdout : PipeChoice,
  stderr : PipeChoice,
  group : GroupChoice,
} deriving (Eq, Debug)

-- # Results

{- | The step of an operation that failed, carried by `SpawnFailed` and
   `StreamFailed`.

   `Validate` is checking the options. `Pipe`, `Fork`, `Chdir` and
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
   - `ProcessBusy`: another operation on the same process is in progress. -}
public export data ProcessError =
  | InvalidSpawn String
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
  debug (StartRejected e) = "StartRejected \{derivedShowWrap (debug e)}"
  debug (StartCleanupPending e _) =
    "StartCleanupPending \{derivedShowWrap (debug e)} <ticket>"

export impl Debug (LaunchProgress process) where
  debug LaunchPending = "LaunchPending"
  debug (LaunchStarted _) = "LaunchStarted <process>"
  debug (LaunchFailed e) = "LaunchFailed \{derivedShowWrap (debug e)}"
  debug LaunchAborted = "LaunchAborted"

choice : PipeChoice -> Int
choice Piped = 0
choice Null = 1

groupCode : GroupChoice -> Int
groupCode SameGroup = 0
groupCode OwnGroup = 1

signalCode : ProcessSignal -> Int
signalCode Terminate = 0
signalCode Kill = 1

rawError : (Int, Int, String) -> ProcessError
rawError (0, _, msg) = InvalidSpawn msg
rawError (1, e, msg) = SpawnFailed Pipe e msg
rawError (2, e, msg) = SpawnFailed Fork e msg
rawError (3, e, msg) = SpawnFailed Chdir e msg
rawError (4, e, msg) = SpawnFailed ExecImage e msg
rawError (5, e, msg) = WaitFailed e msg
rawError (6, e, msg) = CloseFailed e msg
rawError (7, _, msg) = Unsupported msg
rawError (8, _, _) = ProcessClosed
rawError (9, _, _) = StillRunning
rawError (10, _, msg) = Unsupported msg
rawError (11, e, msg) = SpawnFailed LaunchHandshake e msg
rawError (12, _, _) = LaunchCancelled
rawError (13, _, msg) = InvalidIO msg
rawError (14, e, msg) = StreamFailed Read e msg
rawError (15, e, msg) = StreamFailed Write e msg
rawError (16, _, _) = SubmissionQueueFull
rawError (17, _, _) = ProcessBusy
rawError _ = panic "process: invalid error code"

startResult : Result (Int, Int, String, Option (LaunchTicket p)) (Process p) ->
  Result (StartError (LaunchTicket p)) (Process p)
startResult (Ok p) = Ok p
startResult (Err (op, err, msg, None)) =
  Err (StartRejected (rawError (op, err, msg)))
startResult (Err (op, err, msg, Some ticket)) =
  Err (StartCleanupPending (rawError (op, err, msg)) ticket)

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
      opts.argv
      opts.cwd
      opts.env
      (choice opts.stdin)
      (choice opts.stdout)
      (choice opts.stderr)
      (groupCode opts.group))

{- | Starts `program` and waits until the child is running, or the launch
   has failed.

   `Ok` carries the process, which the caller owns until `dispose`. The wait
   lasts as long as the launch does and has no time limit; `submit` is the
   form that does not wait. A running process says nothing about whether the
   program has finished starting up. -}
export
start : (program : String) ->
  SpawnOptions ->
  <Exec program> Result (StartError (LaunchTicket program)) (Process program)
start program opts =
  startResult
    (processStartRaw
      program
      opts.argv
      opts.cwd
      opts.env
      (choice opts.stdin)
      (choice opts.stdout)
      (choice opts.stderr)
      (groupCode opts.group))

{- | Resumes a launch that `start` left unfinished, waiting as `start`
   does.

   On a ticket whose launch was aborted the result is
   `StartRejected LaunchCancelled`. -}
export
retryStart : LaunchTicket p ->
  <Exec p> Result (StartError (LaunchTicket p)) (Process p)
retryStart ticket = startResult (processRetryStartRaw ticket)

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
   status. -}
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
   has been disposed. Nothing is sent in that case. -}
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
   means the child has closed the stream. `limit` must be from 1 to 65536. -}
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
   `Err InvalidIO` when the window runs outside `bytes`. -}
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
streamFd p stream = mapErr rawError (processStreamFdRaw p stream)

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
  (InvalidIO "bad", StreamFailed Read 5 "read", StreamFailed Write 32 "write", ProcessBusy) =>
    True
  _ => False)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DData Public "PipeChoice" () ((variant "Piped" (ConPos)) (variant "Null" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PipeChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Piped") (PCon "Piped")) () (EVar "True")) (arm (PTuple (PCon "Null") (PCon "Null")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PipeChoice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Piped") () (ELit (LString "Piped"))) (arm (PCon "Null") () (ELit (LString "Null")))))))
(DData Public "GroupChoice" () ((variant "SameGroup" (ConPos)) (variant "OwnGroup" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GroupChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SameGroup") (PCon "SameGroup")) () (EVar "True")) (arm (PTuple (PCon "OwnGroup") (PCon "OwnGroup")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "GroupChoice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SameGroup") () (ELit (LString "SameGroup"))) (arm (PCon "OwnGroup") () (ELit (LString "OwnGroup")))))))
(DData Public "ProcessSignal" () ((variant "Terminate" (ConPos)) (variant "Kill" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessSignal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Terminate") (PCon "Terminate")) () (EVar "True")) (arm (PTuple (PCon "Kill") (PCon "Kill")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessSignal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Terminate") () (ELit (LString "Terminate"))) (arm (PCon "Kill") () (ELit (LString "Kill")))))))
(DData Public "SpawnOptions" () ((variant "SpawnOptions" (ConNamed (field "argv" (TyApp (TyCon "List") (TyCon "String"))) (field "cwd" (TyCon "String")) (field "env" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "stdin" (TyCon "PipeChoice")) (field "stdout" (TyCon "PipeChoice")) (field "stderr" (TyCon "PipeChoice")) (field "group" (TyCon "GroupChoice"))))) ())
(DImpl true "Eq" ((TyCon "SpawnOptions")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SpawnOptions" ((rf "argv" (PVar "$der$a0")) (rf "cwd" (PVar "$der$a1")) (rf "env" (PVar "$der$a2")) (rf "stdin" (PVar "$der$a3")) (rf "stdout" (PVar "$der$a4")) (rf "stderr" (PVar "$der$a5")) (rf "group" (PVar "$der$a6"))) false) (PRec "SpawnOptions" ((rf "argv" (PVar "$der$b0")) (rf "cwd" (PVar "$der$b1")) (rf "env" (PVar "$der$b2")) (rf "stdin" (PVar "$der$b3")) (rf "stdout" (PVar "$der$b4")) (rf "stderr" (PVar "$der$b5")) (rf "group" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "SpawnOptions")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SpawnOptions" ((rf "argv" (PVar "$der$a0")) (rf "cwd" (PVar "$der$a1")) (rf "env" (PVar "$der$a2")) (rf "stdin" (PVar "$der$a3")) (rf "stdout" (PVar "$der$a4")) (rf "stderr" (PVar "$der$a5")) (rf "group" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SpawnOptions {")) (ELit (LString " argv = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", cwd = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", env = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", stdin = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", stdout = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", stderr = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", group = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DData Public "ProcessOperation" () ((variant "Validate" (ConPos)) (variant "Pipe" (ConPos)) (variant "Fork" (ConPos)) (variant "Chdir" (ConPos)) (variant "ExecImage" (ConPos)) (variant "Wait" (ConPos)) (variant "Close" (ConPos)) (variant "LaunchHandshake" (ConPos)) (variant "Read" (ConPos)) (variant "Write" (ConPos)) (variant "StreamLookup" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessOperation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Validate") (PCon "Validate")) () (EVar "True")) (arm (PTuple (PCon "Pipe") (PCon "Pipe")) () (EVar "True")) (arm (PTuple (PCon "Fork") (PCon "Fork")) () (EVar "True")) (arm (PTuple (PCon "Chdir") (PCon "Chdir")) () (EVar "True")) (arm (PTuple (PCon "ExecImage") (PCon "ExecImage")) () (EVar "True")) (arm (PTuple (PCon "Wait") (PCon "Wait")) () (EVar "True")) (arm (PTuple (PCon "Close") (PCon "Close")) () (EVar "True")) (arm (PTuple (PCon "LaunchHandshake") (PCon "LaunchHandshake")) () (EVar "True")) (arm (PTuple (PCon "Read") (PCon "Read")) () (EVar "True")) (arm (PTuple (PCon "Write") (PCon "Write")) () (EVar "True")) (arm (PTuple (PCon "StreamLookup") (PCon "StreamLookup")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessOperation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Validate") () (ELit (LString "Validate"))) (arm (PCon "Pipe") () (ELit (LString "Pipe"))) (arm (PCon "Fork") () (ELit (LString "Fork"))) (arm (PCon "Chdir") () (ELit (LString "Chdir"))) (arm (PCon "ExecImage") () (ELit (LString "ExecImage"))) (arm (PCon "Wait") () (ELit (LString "Wait"))) (arm (PCon "Close") () (ELit (LString "Close"))) (arm (PCon "LaunchHandshake") () (ELit (LString "LaunchHandshake"))) (arm (PCon "Read") () (ELit (LString "Read"))) (arm (PCon "Write") () (ELit (LString "Write"))) (arm (PCon "StreamLookup") () (ELit (LString "StreamLookup")))))))
(DData Public "ProcessError" () ((variant "InvalidSpawn" (ConPos (TyCon "String"))) (variant "SpawnFailed" (ConPos (TyCon "ProcessOperation") (TyCon "Int") (TyCon "String"))) (variant "ProcessClosed" (ConPos)) (variant "StillRunning" (ConPos)) (variant "WaitFailed" (ConPos (TyCon "Int") (TyCon "String"))) (variant "CloseFailed" (ConPos (TyCon "Int") (TyCon "String"))) (variant "Unsupported" (ConPos (TyCon "String"))) (variant "LaunchCancelled" (ConPos)) (variant "InvalidIO" (ConPos (TyCon "String"))) (variant "StreamFailed" (ConPos (TyCon "ProcessOperation") (TyCon "Int") (TyCon "String"))) (variant "SubmissionQueueFull" (ConPos)) (variant "ProcessBusy" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InvalidSpawn" (PVar "$der$a0")) (PCon "InvalidSpawn" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SpawnFailed" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "SpawnFailed" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "ProcessClosed") (PCon "ProcessClosed")) () (EVar "True")) (arm (PTuple (PCon "StillRunning") (PCon "StillRunning")) () (EVar "True")) (arm (PTuple (PCon "WaitFailed" (PVar "$der$a0") (PVar "$der$a1")) (PCon "WaitFailed" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "CloseFailed" (PVar "$der$a0") (PVar "$der$a1")) (PCon "CloseFailed" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Unsupported" (PVar "$der$a0")) (PCon "Unsupported" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LaunchCancelled") (PCon "LaunchCancelled")) () (EVar "True")) (arm (PTuple (PCon "InvalidIO" (PVar "$der$a0")) (PCon "InvalidIO" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "StreamFailed" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "StreamFailed" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "SubmissionQueueFull") (PCon "SubmissionQueueFull")) () (EVar "True")) (arm (PTuple (PCon "ProcessBusy") (PCon "ProcessBusy")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "InvalidSpawn" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidSpawn ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SpawnFailed" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SpawnFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "ProcessClosed") () (ELit (LString "ProcessClosed"))) (arm (PCon "StillRunning") () (ELit (LString "StillRunning"))) (arm (PCon "WaitFailed" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WaitFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "CloseFailed" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CloseFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Unsupported" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Unsupported ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LaunchCancelled") () (ELit (LString "LaunchCancelled"))) (arm (PCon "InvalidIO" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidIO ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "StreamFailed" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "StreamFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "SubmissionQueueFull") () (ELit (LString "SubmissionQueueFull"))) (arm (PCon "ProcessBusy") () (ELit (LString "ProcessBusy")))))))
(DData Public "OutputStream" () ((variant "ChildStdout" (ConPos)) (variant "ChildStderr" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OutputStream")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ChildStdout") (PCon "ChildStdout")) () (EVar "True")) (arm (PTuple (PCon "ChildStderr") (PCon "ChildStderr")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OutputStream")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ChildStdout") () (ELit (LString "ChildStdout"))) (arm (PCon "ChildStderr") () (ELit (LString "ChildStderr")))))))
(DData Public "ExitStatus" () ((variant "Exited" (ConPos (TyCon "Int"))) (variant "Signalled" (ConPos (TyCon "Int") (TyCon "Bool")))) ())
(DImpl true "Eq" ((TyCon "ExitStatus")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Exited" (PVar "$der$a0")) (PCon "Exited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Signalled" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Signalled" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ExitStatus")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Exited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Exited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Signalled" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Signalled ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "StartError" ("ticket") ((variant "StartRejected" (ConPos (TyCon "ProcessError"))) (variant "StartCleanupPending" (ConPos (TyCon "ProcessError") (TyVar "ticket")))) ())
(DData Public "LaunchProgress" ("process") ((variant "LaunchPending" (ConPos)) (variant "LaunchStarted" (ConPos (TyVar "process"))) (variant "LaunchFailed" (ConPos (TyCon "ProcessError"))) (variant "LaunchAborted" (ConPos))) ())
(DImpl true "Debug" ((TyApp (TyCon "StartError") (TyVar "ticket"))) () ((im "debug" ((PCon "StartRejected" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "StartRejected ")) (EApp (EVar "$core.display") (EApp (EVar "derivedShowWrap") (EApp (EVar "debug") (EVar "e"))))) (ELit (LString "")))) (im "debug" ((PCon "StartCleanupPending" (PVar "e") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "StartCleanupPending ")) (EApp (EVar "$core.display") (EApp (EVar "derivedShowWrap") (EApp (EVar "debug") (EVar "e"))))) (ELit (LString " <ticket>"))))))
(DImpl true "Debug" ((TyApp (TyCon "LaunchProgress") (TyVar "process"))) () ((im "debug" ((PCon "LaunchPending")) (ELit (LString "LaunchPending"))) (im "debug" ((PCon "LaunchStarted" PWild)) (ELit (LString "LaunchStarted <process>"))) (im "debug" ((PCon "LaunchFailed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "LaunchFailed ")) (EApp (EVar "$core.display") (EApp (EVar "derivedShowWrap") (EApp (EVar "debug") (EVar "e"))))) (ELit (LString "")))) (im "debug" ((PCon "LaunchAborted")) (ELit (LString "LaunchAborted")))))
(DTypeSig false "choice" (TyFun (TyCon "PipeChoice") (TyCon "Int")))
(DFunDef false "choice" ((PCon "Piped")) (ELit (LInt 0)))
(DFunDef false "choice" ((PCon "Null")) (ELit (LInt 1)))
(DTypeSig false "groupCode" (TyFun (TyCon "GroupChoice") (TyCon "Int")))
(DFunDef false "groupCode" ((PCon "SameGroup")) (ELit (LInt 0)))
(DFunDef false "groupCode" ((PCon "OwnGroup")) (ELit (LInt 1)))
(DTypeSig false "signalCode" (TyFun (TyCon "ProcessSignal") (TyCon "Int")))
(DFunDef false "signalCode" ((PCon "Terminate")) (ELit (LInt 0)))
(DFunDef false "signalCode" ((PCon "Kill")) (ELit (LInt 1)))
(DTypeSig false "rawError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "ProcessError")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 0)) PWild (PVar "msg"))) (EApp (EVar "InvalidSpawn") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 1)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "Pipe")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 2)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "Fork")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 3)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "Chdir")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 4)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "ExecImage")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 5)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "WaitFailed") (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 6)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "CloseFailed") (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 7)) PWild (PVar "msg"))) (EApp (EVar "Unsupported") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 8)) PWild PWild)) (EVar "ProcessClosed"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 9)) PWild PWild)) (EVar "StillRunning"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 10)) PWild (PVar "msg"))) (EApp (EVar "Unsupported") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 11)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "LaunchHandshake")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 12)) PWild PWild)) (EVar "LaunchCancelled"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 13)) PWild (PVar "msg"))) (EApp (EVar "InvalidIO") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 14)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "StreamFailed") (EVar "Read")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 15)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "StreamFailed") (EVar "Write")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 16)) PWild PWild)) (EVar "SubmissionQueueFull"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 17)) PWild PWild)) (EVar "ProcessBusy"))
(DFunDef false "rawError" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid error code"))))
(DTypeSig false "startResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "LaunchTicket") (TyVar "p"))))) (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p")))))
(DFunDef false "startResult" ((PCon "Ok" (PVar "p"))) (EApp (EVar "Ok") (EVar "p")))
(DFunDef false "startResult" ((PCon "Err" (PTuple (PVar "op") (PVar "err") (PVar "msg") (PCon "None")))) (EApp (EVar "Err") (EApp (EVar "StartRejected") (EApp (EVar "rawError") (ETuple (EVar "op") (EVar "err") (EVar "msg"))))))
(DFunDef false "startResult" ((PCon "Err" (PTuple (PVar "op") (PVar "err") (PVar "msg") (PCon "Some" (PVar "ticket"))))) (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EApp (EVar "rawError") (ETuple (EVar "op") (EVar "err") (EVar "msg")))) (EVar "ticket"))))
(DTypeSig false "progressResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchProgress") (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "progressResult" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EApp (EVar "rawError") (EVar "e"))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 0)) (PCon "None") (PCon "None")))) (EApp (EVar "Ok") (EVar "LaunchPending")))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 1)) (PCon "Some" (PVar "p")) (PCon "None")))) (EApp (EVar "Ok") (EApp (EVar "LaunchStarted") (EVar "p"))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 2)) (PCon "None") (PCon "Some" (PVar "e"))))) (EApp (EVar "Ok") (EApp (EVar "LaunchFailed") (EApp (EVar "rawError") (EVar "e")))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 3)) (PCon "None") (PCon "None")))) (EApp (EVar "Ok") (EVar "LaunchAborted")))
(DFunDef false "progressResult" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid launch progress ABI"))))
(DTypeSig true "submit" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchTicket") (TyVar "program")))))))
(DFunDef false "submit" ((PVar "program") (PVar "opts")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "processSubmitRaw") (EVar "program")) (EFieldAccess (EVar "opts") "argv")) (EFieldAccess (EVar "opts") "cwd")) (EFieldAccess (EVar "opts") "env")) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdin"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdout"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stderr"))) (EApp (EVar "groupCode") (EFieldAccess (EVar "opts") "group")))))
(DTypeSig true "start" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyCon "Process") (TyVar "program")))))))
(DFunDef false "start" ((PVar "program") (PVar "opts")) (EApp (EVar "startResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "processStartRaw") (EVar "program")) (EFieldAccess (EVar "opts") "argv")) (EFieldAccess (EVar "opts") "cwd")) (EFieldAccess (EVar "opts") "env")) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdin"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdout"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stderr"))) (EApp (EVar "groupCode") (EFieldAccess (EVar "opts") "group")))))
(DTypeSig true "retryStart" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "retryStart" ((PVar "ticket")) (EApp (EVar "startResult") (EApp (EVar "processRetryStartRaw") (EVar "ticket"))))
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
(DFunDef false "streamFd" ((PVar "p") (PVar "stream")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EVar "processStreamFdRaw") (EVar "p")) (EVar "stream"))))
(DUse false (UseGroup ("test") ((mem "expectTrue" false))))
(DTest false "launch progress decodes pending, failed, and aborted shapes" (EBlock (DoLet false false (PVar "pending") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 0)) (EVar "None") (EVar "None"))))) (DoLet false false (PVar "failed") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 2)) (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 12)) (ELit (LInt 0)) (ELit (LString "cancelled")))))))) (DoLet false false (PVar "aborted") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 3)) (EVar "None") (EVar "None"))))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "pending") (EVar "failed") (EVar "aborted")) (arm (PTuple (PCon "Ok" (PCon "LaunchPending")) (PCon "Ok" (PCon "LaunchFailed" (PCon "LaunchCancelled"))) (PCon "Ok" (PCon "LaunchAborted"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "stream errors preserve operation and busy state" (EApp (EVar "expectTrue") (EMatch (ETuple (EApp (EVar "rawError") (ETuple (ELit (LInt 13)) (ELit (LInt 0)) (ELit (LString "bad")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 14)) (ELit (LInt 5)) (ELit (LString "read")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 15)) (ELit (LInt 32)) (ELit (LString "write")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 17)) (ELit (LInt 0)) (ELit (LString "busy"))))) (arm (PTuple (PCon "InvalidIO" (PLit (LString "bad"))) (PCon "StreamFailed" (PCon "Read") (PLit (LInt 5)) (PLit (LString "read"))) (PCon "StreamFailed" (PCon "Write") (PLit (LInt 32)) (PLit (LString "write"))) (PCon "ProcessBusy")) () (EVar "True")) (arm PWild () (EVar "False")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DData Public "PipeChoice" () ((variant "Piped" (ConPos)) (variant "Null" (ConPos))) ())
(DImpl true "Eq" ((TyCon "PipeChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Piped") (PCon "Piped")) () (EVar "True")) (arm (PTuple (PCon "Null") (PCon "Null")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PipeChoice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Piped") () (ELit (LString "Piped"))) (arm (PCon "Null") () (ELit (LString "Null")))))))
(DData Public "GroupChoice" () ((variant "SameGroup" (ConPos)) (variant "OwnGroup" (ConPos))) ())
(DImpl true "Eq" ((TyCon "GroupChoice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SameGroup") (PCon "SameGroup")) () (EVar "True")) (arm (PTuple (PCon "OwnGroup") (PCon "OwnGroup")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "GroupChoice")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SameGroup") () (ELit (LString "SameGroup"))) (arm (PCon "OwnGroup") () (ELit (LString "OwnGroup")))))))
(DData Public "ProcessSignal" () ((variant "Terminate" (ConPos)) (variant "Kill" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessSignal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Terminate") (PCon "Terminate")) () (EVar "True")) (arm (PTuple (PCon "Kill") (PCon "Kill")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessSignal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Terminate") () (ELit (LString "Terminate"))) (arm (PCon "Kill") () (ELit (LString "Kill")))))))
(DData Public "SpawnOptions" () ((variant "SpawnOptions" (ConNamed (field "argv" (TyApp (TyCon "List") (TyCon "String"))) (field "cwd" (TyCon "String")) (field "env" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "stdin" (TyCon "PipeChoice")) (field "stdout" (TyCon "PipeChoice")) (field "stderr" (TyCon "PipeChoice")) (field "group" (TyCon "GroupChoice"))))) ())
(DImpl true "Eq" ((TyCon "SpawnOptions")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "SpawnOptions" ((rf "argv" (PVar "$der$a0")) (rf "cwd" (PVar "$der$a1")) (rf "env" (PVar "$der$a2")) (rf "stdin" (PVar "$der$a3")) (rf "stdout" (PVar "$der$a4")) (rf "stderr" (PVar "$der$a5")) (rf "group" (PVar "$der$a6"))) false) (PRec "SpawnOptions" ((rf "argv" (PVar "$der$b0")) (rf "cwd" (PVar "$der$b1")) (rf "env" (PVar "$der$b2")) (rf "stdin" (PVar "$der$b3")) (rf "stdout" (PVar "$der$b4")) (rf "stderr" (PVar "$der$b5")) (rf "group" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "SpawnOptions")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "SpawnOptions" ((rf "argv" (PVar "$der$a0")) (rf "cwd" (PVar "$der$a1")) (rf "env" (PVar "$der$a2")) (rf "stdin" (PVar "$der$a3")) (rf "stdout" (PVar "$der$a4")) (rf "stderr" (PVar "$der$a5")) (rf "group" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SpawnOptions {")) (ELit (LString " argv = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", cwd = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", env = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", stdin = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", stdout = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", stderr = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", group = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DData Public "ProcessOperation" () ((variant "Validate" (ConPos)) (variant "Pipe" (ConPos)) (variant "Fork" (ConPos)) (variant "Chdir" (ConPos)) (variant "ExecImage" (ConPos)) (variant "Wait" (ConPos)) (variant "Close" (ConPos)) (variant "LaunchHandshake" (ConPos)) (variant "Read" (ConPos)) (variant "Write" (ConPos)) (variant "StreamLookup" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessOperation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Validate") (PCon "Validate")) () (EVar "True")) (arm (PTuple (PCon "Pipe") (PCon "Pipe")) () (EVar "True")) (arm (PTuple (PCon "Fork") (PCon "Fork")) () (EVar "True")) (arm (PTuple (PCon "Chdir") (PCon "Chdir")) () (EVar "True")) (arm (PTuple (PCon "ExecImage") (PCon "ExecImage")) () (EVar "True")) (arm (PTuple (PCon "Wait") (PCon "Wait")) () (EVar "True")) (arm (PTuple (PCon "Close") (PCon "Close")) () (EVar "True")) (arm (PTuple (PCon "LaunchHandshake") (PCon "LaunchHandshake")) () (EVar "True")) (arm (PTuple (PCon "Read") (PCon "Read")) () (EVar "True")) (arm (PTuple (PCon "Write") (PCon "Write")) () (EVar "True")) (arm (PTuple (PCon "StreamLookup") (PCon "StreamLookup")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessOperation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Validate") () (ELit (LString "Validate"))) (arm (PCon "Pipe") () (ELit (LString "Pipe"))) (arm (PCon "Fork") () (ELit (LString "Fork"))) (arm (PCon "Chdir") () (ELit (LString "Chdir"))) (arm (PCon "ExecImage") () (ELit (LString "ExecImage"))) (arm (PCon "Wait") () (ELit (LString "Wait"))) (arm (PCon "Close") () (ELit (LString "Close"))) (arm (PCon "LaunchHandshake") () (ELit (LString "LaunchHandshake"))) (arm (PCon "Read") () (ELit (LString "Read"))) (arm (PCon "Write") () (ELit (LString "Write"))) (arm (PCon "StreamLookup") () (ELit (LString "StreamLookup")))))))
(DData Public "ProcessError" () ((variant "InvalidSpawn" (ConPos (TyCon "String"))) (variant "SpawnFailed" (ConPos (TyCon "ProcessOperation") (TyCon "Int") (TyCon "String"))) (variant "ProcessClosed" (ConPos)) (variant "StillRunning" (ConPos)) (variant "WaitFailed" (ConPos (TyCon "Int") (TyCon "String"))) (variant "CloseFailed" (ConPos (TyCon "Int") (TyCon "String"))) (variant "Unsupported" (ConPos (TyCon "String"))) (variant "LaunchCancelled" (ConPos)) (variant "InvalidIO" (ConPos (TyCon "String"))) (variant "StreamFailed" (ConPos (TyCon "ProcessOperation") (TyCon "Int") (TyCon "String"))) (variant "SubmissionQueueFull" (ConPos)) (variant "ProcessBusy" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ProcessError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InvalidSpawn" (PVar "$der$a0")) (PCon "InvalidSpawn" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "SpawnFailed" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "SpawnFailed" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "ProcessClosed") (PCon "ProcessClosed")) () (EVar "True")) (arm (PTuple (PCon "StillRunning") (PCon "StillRunning")) () (EVar "True")) (arm (PTuple (PCon "WaitFailed" (PVar "$der$a0") (PVar "$der$a1")) (PCon "WaitFailed" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "CloseFailed" (PVar "$der$a0") (PVar "$der$a1")) (PCon "CloseFailed" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Unsupported" (PVar "$der$a0")) (PCon "Unsupported" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LaunchCancelled") (PCon "LaunchCancelled")) () (EVar "True")) (arm (PTuple (PCon "InvalidIO" (PVar "$der$a0")) (PCon "InvalidIO" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "StreamFailed" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "StreamFailed" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "SubmissionQueueFull") (PCon "SubmissionQueueFull")) () (EVar "True")) (arm (PTuple (PCon "ProcessBusy") (PCon "ProcessBusy")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ProcessError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "InvalidSpawn" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidSpawn ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "SpawnFailed" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SpawnFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "ProcessClosed") () (ELit (LString "ProcessClosed"))) (arm (PCon "StillRunning") () (ELit (LString "StillRunning"))) (arm (PCon "WaitFailed" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WaitFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "CloseFailed" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CloseFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Unsupported" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Unsupported ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LaunchCancelled") () (ELit (LString "LaunchCancelled"))) (arm (PCon "InvalidIO" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "InvalidIO ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "StreamFailed" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "StreamFailed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "SubmissionQueueFull") () (ELit (LString "SubmissionQueueFull"))) (arm (PCon "ProcessBusy") () (ELit (LString "ProcessBusy")))))))
(DData Public "OutputStream" () ((variant "ChildStdout" (ConPos)) (variant "ChildStderr" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OutputStream")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ChildStdout") (PCon "ChildStdout")) () (EVar "True")) (arm (PTuple (PCon "ChildStderr") (PCon "ChildStderr")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OutputStream")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ChildStdout") () (ELit (LString "ChildStdout"))) (arm (PCon "ChildStderr") () (ELit (LString "ChildStderr")))))))
(DData Public "ExitStatus" () ((variant "Exited" (ConPos (TyCon "Int"))) (variant "Signalled" (ConPos (TyCon "Int") (TyCon "Bool")))) ())
(DImpl true "Eq" ((TyCon "ExitStatus")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Exited" (PVar "$der$a0")) (PCon "Exited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Signalled" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Signalled" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ExitStatus")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Exited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Exited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Signalled" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Signalled ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "StartError" ("ticket") ((variant "StartRejected" (ConPos (TyCon "ProcessError"))) (variant "StartCleanupPending" (ConPos (TyCon "ProcessError") (TyVar "ticket")))) ())
(DData Public "LaunchProgress" ("process") ((variant "LaunchPending" (ConPos)) (variant "LaunchStarted" (ConPos (TyVar "process"))) (variant "LaunchFailed" (ConPos (TyCon "ProcessError"))) (variant "LaunchAborted" (ConPos))) ())
(DImpl true "Debug" ((TyApp (TyCon "StartError") (TyVar "ticket"))) () ((im "debug" ((PCon "StartRejected" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "StartRejected ")) (EApp (EVar "$core.display") (EApp (EVar "derivedShowWrap") (EApp (EMethodRef "debug") (EVar "e"))))) (ELit (LString "")))) (im "debug" ((PCon "StartCleanupPending" (PVar "e") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "StartCleanupPending ")) (EApp (EVar "$core.display") (EApp (EVar "derivedShowWrap") (EApp (EMethodRef "debug") (EVar "e"))))) (ELit (LString " <ticket>"))))))
(DImpl true "Debug" ((TyApp (TyCon "LaunchProgress") (TyVar "process"))) () ((im "debug" ((PCon "LaunchPending")) (ELit (LString "LaunchPending"))) (im "debug" ((PCon "LaunchStarted" PWild)) (ELit (LString "LaunchStarted <process>"))) (im "debug" ((PCon "LaunchFailed" (PVar "e"))) (EBinOp "++" (EBinOp "++" (ELit (LString "LaunchFailed ")) (EApp (EVar "$core.display") (EApp (EVar "derivedShowWrap") (EApp (EMethodRef "debug") (EVar "e"))))) (ELit (LString "")))) (im "debug" ((PCon "LaunchAborted")) (ELit (LString "LaunchAborted")))))
(DTypeSig false "choice" (TyFun (TyCon "PipeChoice") (TyCon "Int")))
(DFunDef false "choice" ((PCon "Piped")) (ELit (LInt 0)))
(DFunDef false "choice" ((PCon "Null")) (ELit (LInt 1)))
(DTypeSig false "groupCode" (TyFun (TyCon "GroupChoice") (TyCon "Int")))
(DFunDef false "groupCode" ((PCon "SameGroup")) (ELit (LInt 0)))
(DFunDef false "groupCode" ((PCon "OwnGroup")) (ELit (LInt 1)))
(DTypeSig false "signalCode" (TyFun (TyCon "ProcessSignal") (TyCon "Int")))
(DFunDef false "signalCode" ((PCon "Terminate")) (ELit (LInt 0)))
(DFunDef false "signalCode" ((PCon "Kill")) (ELit (LInt 1)))
(DTypeSig false "rawError" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyCon "ProcessError")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 0)) PWild (PVar "msg"))) (EApp (EVar "InvalidSpawn") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 1)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "Pipe")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 2)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "Fork")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 3)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "Chdir")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 4)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "ExecImage")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 5)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "WaitFailed") (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 6)) (PVar "e") (PVar "msg"))) (EApp (EApp (EVar "CloseFailed") (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 7)) PWild (PVar "msg"))) (EApp (EVar "Unsupported") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 8)) PWild PWild)) (EVar "ProcessClosed"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 9)) PWild PWild)) (EVar "StillRunning"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 10)) PWild (PVar "msg"))) (EApp (EVar "Unsupported") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 11)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "SpawnFailed") (EVar "LaunchHandshake")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 12)) PWild PWild)) (EVar "LaunchCancelled"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 13)) PWild (PVar "msg"))) (EApp (EVar "InvalidIO") (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 14)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "StreamFailed") (EVar "Read")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 15)) (PVar "e") (PVar "msg"))) (EApp (EApp (EApp (EVar "StreamFailed") (EVar "Write")) (EVar "e")) (EVar "msg")))
(DFunDef false "rawError" ((PTuple (PLit (LInt 16)) PWild PWild)) (EVar "SubmissionQueueFull"))
(DFunDef false "rawError" ((PTuple (PLit (LInt 17)) PWild PWild)) (EVar "ProcessBusy"))
(DFunDef false "rawError" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid error code"))))
(DTypeSig false "startResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "LaunchTicket") (TyVar "p"))))) (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p")))))
(DFunDef false "startResult" ((PCon "Ok" (PVar "p"))) (EApp (EVar "Ok") (EVar "p")))
(DFunDef false "startResult" ((PCon "Err" (PTuple (PVar "op") (PVar "err") (PVar "msg") (PCon "None")))) (EApp (EVar "Err") (EApp (EVar "StartRejected") (EApp (EVar "rawError") (ETuple (EVar "op") (EVar "err") (EVar "msg"))))))
(DFunDef false "startResult" ((PCon "Err" (PTuple (PVar "op") (PVar "err") (PVar "msg") (PCon "Some" (PVar "ticket"))))) (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EApp (EVar "rawError") (ETuple (EVar "op") (EVar "err") (EVar "msg")))) (EVar "ticket"))))
(DTypeSig false "progressResult" (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchProgress") (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "progressResult" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EApp (EVar "rawError") (EVar "e"))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 0)) (PCon "None") (PCon "None")))) (EApp (EVar "Ok") (EVar "LaunchPending")))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 1)) (PCon "Some" (PVar "p")) (PCon "None")))) (EApp (EVar "Ok") (EApp (EVar "LaunchStarted") (EVar "p"))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 2)) (PCon "None") (PCon "Some" (PVar "e"))))) (EApp (EVar "Ok") (EApp (EVar "LaunchFailed") (EApp (EVar "rawError") (EVar "e")))))
(DFunDef false "progressResult" ((PCon "Ok" (PTuple (PLit (LInt 3)) (PCon "None") (PCon "None")))) (EApp (EVar "Ok") (EVar "LaunchAborted")))
(DFunDef false "progressResult" (PWild) (EApp (EVar "panic") (ELit (LString "process: invalid launch progress ABI"))))
(DTypeSig true "submit" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "LaunchTicket") (TyVar "program")))))))
(DFunDef false "submit" ((PVar "program") (PVar "opts")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "processSubmitRaw") (EVar "program")) (EFieldAccess (EVar "opts") "argv")) (EFieldAccess (EVar "opts") "cwd")) (EFieldAccess (EVar "opts") "env")) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdin"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdout"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stderr"))) (EApp (EVar "groupCode") (EFieldAccess (EVar "opts") "group")))))
(DTypeSig true "start" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyCon "Process") (TyVar "program")))))))
(DFunDef false "start" ((PVar "program") (PVar "opts")) (EApp (EVar "startResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "processStartRaw") (EVar "program")) (EFieldAccess (EVar "opts") "argv")) (EFieldAccess (EVar "opts") "cwd")) (EFieldAccess (EVar "opts") "env")) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdin"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stdout"))) (EApp (EVar "choice") (EFieldAccess (EVar "opts") "stderr"))) (EApp (EVar "groupCode") (EFieldAccess (EVar "opts") "group")))))
(DTypeSig true "retryStart" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "retryStart" ((PVar "ticket")) (EApp (EVar "startResult") (EApp (EVar "processRetryStartRaw") (EVar "ticket"))))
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
(DFunDef false "streamFd" ((PVar "p") (PVar "stream")) (EApp (EApp (EVar "mapErr") (EVar "rawError")) (EApp (EApp (EVar "processStreamFdRaw") (EVar "p")) (EVar "stream"))))
(DUse false (UseGroup ("test") ((mem "expectTrue" false))))
(DTest false "launch progress decodes pending, failed, and aborted shapes" (EBlock (DoLet false false (PVar "pending") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 0)) (EVar "None") (EVar "None"))))) (DoLet false false (PVar "failed") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 2)) (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 12)) (ELit (LInt 0)) (ELit (LString "cancelled")))))))) (DoLet false false (PVar "aborted") (EApp (EVar "progressResult") (EApp (EVar "Ok") (ETuple (ELit (LInt 3)) (EVar "None") (EVar "None"))))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "pending") (EVar "failed") (EVar "aborted")) (arm (PTuple (PCon "Ok" (PCon "LaunchPending")) (PCon "Ok" (PCon "LaunchFailed" (PCon "LaunchCancelled"))) (PCon "Ok" (PCon "LaunchAborted"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "stream errors preserve operation and busy state" (EApp (EVar "expectTrue") (EMatch (ETuple (EApp (EVar "rawError") (ETuple (ELit (LInt 13)) (ELit (LInt 0)) (ELit (LString "bad")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 14)) (ELit (LInt 5)) (ELit (LString "read")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 15)) (ELit (LInt 32)) (ELit (LString "write")))) (EApp (EVar "rawError") (ETuple (ELit (LInt 17)) (ELit (LInt 0)) (ELit (LString "busy"))))) (arm (PTuple (PCon "InvalidIO" (PLit (LString "bad"))) (PCon "StreamFailed" (PCon "Read") (PLit (LInt 5)) (PLit (LString "read"))) (PCon "StreamFailed" (PCon "Write") (PLit (LInt 32)) (PLit (LString "write"))) (PCon "ProcessBusy")) () (EVar "True")) (arm PWild () (EVar "False")))))
