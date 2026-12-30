# META
source_lines=589
stages=DESUGAR,MARK
# SOURCE
{- | Child processes under the async scheduler: reads, writes, waits and
   launches that park the task until they finish, a deadline passes, or
   they are cancelled.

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
   running; stop it with `terminateUntil` before `process.dispose`. -}

import async.{
  Async, Wait, liftIO, attempt, awaitAny, checkpoint, waitRead, waitWrite,
  onCancel, shield, sleep
}
import async.cancel_token.{CancelToken}
import async.deadline.{Deadline}
import bytes.{Bytes}
import bytes as B
import list.{reverse}
import process.{
  ProcessError(..), OutputStream, outputStreamCode, ExitStatus, tryRead,
  tryWrite, streamFd, exitFd, pollExit, SpawnOptions, StartError(..),
  LaunchProgress(..), submit, checkStart, abortStart, ProcessSignal(..), signal,
  launchPaths
}
import time.duration.{Duration, millis, toMillis}

-- # Results

{- | How a read ended: `Read` with the bytes that arrived, `EndOfStream`
   when the other side closed the stream, or the reason it stopped early. -}
public export data ReadResult =
  | Read Bytes
  | EndOfStream
  | ReadTimedOut
  | ReadCancelled
  deriving (Eq, Debug)

{- | How `drainUntil` ended, with the bytes it read: `Drained` when the
   stream ended, `DrainLimited` when the child wrote more than the limit, or
   the reason it stopped early. -}
public export data DrainResult =
  | Drained Bytes
  | DrainLimited Bytes
  | DrainTimedOut Bytes
  | DrainCancelled Bytes
  deriving (Eq, Debug)

{- | How a write ended. Every case carries the number of bytes written
   before it ended, which for `Written` is all of them. -}
public export data WriteResult =
  | Written Int
  | WriteTimedOut Int
  | WriteCancelled Int
  deriving (Eq, Debug)

{- | How a wait ended: `ChildExited` with the child's exit status, or the
   reason the wait stopped early. -}
public export data WaitResult =
  | ChildExited ExitStatus
  | WaitTimedOut
  | WaitCancelled
  deriving (Eq, Debug)

-- # Stopping and parking

-- Why an operation must stop now, cancellation first: `Some True` for a
-- cancelled token, `Some False` for a passed deadline.
stop : Deadline -> CancelToken -> <Clock | e> Option Bool
stop deadline token =
  if CancelToken.isCancelledNow token then
    Some True
  else if Deadline.expiredNow deadline then
    Some False
  else
    None

park : Deadline ->
  CancelToken ->
  List (Wait <Clock | e>) ->
  Async <Clock | e> Unit
park deadline token extra = parkFor (millis 10) deadline token extra

-- `park` with the tick the caller chooses: how long the task sleeps when
-- nothing in `extra` wakes it first.
parkFor : Duration ->
  Deadline ->
  CancelToken ->
  List (Wait <Clock | e>) ->
  Async <Clock | e> Unit
parkFor nap deadline token extra = deferThen (Deadline.after nap) (tick =>
  awaitAny
    (Deadline.wait (min deadline tick) :: CancelToken.wait token :: extra))

-- How long to sleep before look number `looks` at a launch. Nothing the
-- scheduler can poll becomes ready when a launch settles, so the wait is a
-- nap: a millisecond for the first looks, since a child is usually running
-- well inside one, then the ordinary tick for a program that is slow to load.
launchNap : Int -> Duration
launchNap looks = if looks < 50 then millis 1 else millis 10

-- # Reading and writing

{- | Reads one chunk of at most `limit` bytes from `stream`, parking until
   some arrive.

   The result is whatever one read delivers, not a whole message: call it
   again for more. A read that stops early has consumed nothing. -}
export
readUntil : Process p ->
  OutputStream ->
  Int ->
  Deadline ->
  CancelToken ->
  Async <Clock, Exec p | e> (Result ProcessError ReadResult)
readUntil p stream limit deadline token =
  deferThen
    (attempt (_ => match stop deadline token
      Some True => deferPure (Ok ReadCancelled)
      Some False => deferPure (Ok ReadTimedOut)
      None => match tryRead p stream limit
        Ok (Some bytes) =>
          deferPure
            (Ok (if B.length bytes == 0 then EndOfStream else Read bytes))
        Ok None | Err ProcessBusy => parkRead p stream limit deadline token
        Err err => deferPure (Err err)))
    identity

-- Parks until `stream` is readable or the read must stop, then reads again.
parkRead : Process p ->
  OutputStream ->
  Int ->
  Deadline ->
  CancelToken ->
  <Exec p> Async <Clock, Exec p | e> (Result ProcessError ReadResult)
parkRead p stream limit deadline token =
  match streamFd p (outputStreamCode stream)
    Ok fd => deferThen (park deadline token [waitRead fd]) (_ =>
      readUntil p stream limit deadline token)
    Err ProcessBusy => deferThen (park deadline token []) (_ =>
      readUntil p stream limit deadline token)
    Err err => deferPure (Err err)

{- | Writes all of `bytes` to the child's standard input, parking whenever
   the pipe is full.

   A write that stops early reports how many bytes it had written, and so
   does a failed one, in the second half of its `Err`. To resume, write the
   rest of `bytes`, from that count on. A write that has put every byte out
   answers `Written`, whatever has become of its deadline and its token by
   then. -}
export
writeUntil : Process p ->
  Bytes ->
  Deadline ->
  CancelToken ->
  Async <Clock, Exec p | e> (Result (ProcessError, Int) WriteResult)
writeUntil p bytes deadline token =
  checkpoint (writeFrom 0 p bytes deadline token)

-- `writeUntil` with the first `offset` bytes already written.
writeFrom : Int ->
  Process p ->
  Bytes ->
  Deadline ->
  CancelToken ->
  Async <Clock, Exec p | e> (Result (ProcessError, Int) WriteResult)
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
writeFrom offset p bytes deadline token =
  deferThen
    (lookWhen (offset < B.length bytes) (_ =>
      if offset == B.length bytes then
        deferPure (Ok (Written offset))
      else match stop deadline token
        Some True => deferPure (Ok (WriteCancelled offset))
        Some False => deferPure (Ok (WriteTimedOut offset))
        None => match tryWrite p bytes offset (B.length bytes - offset)
          Ok (Some n) => writeFrom (offset + n) p bytes deadline token
          Ok None | Err ProcessBusy => parkWrite offset p bytes deadline token
          Err err => deferPure (Err (err, offset))))
    identity

-- A look of a write.  While there is more to write it is an `attempt`: a
-- pipe that takes every chunk at once never parks the task, and a cancelled
-- one would write everything.  With nothing left the look only answers, and
-- is made whatever became of the task: the whole message has gone out, and a
-- task ended there would have its caller told that the write did not happen.
-- It answers without asking the deadline or the token, which a finalizer of
-- the task's own cancellation may have cancelled in the turns before it.
lookWhen : Bool -> (Unit -> <e> a) -> Async e a
lookWhen more act = if more then attempt act else liftIO act

-- Parks until the child's standard input is writable or the write must stop,
-- then writes again.
parkWrite : Int ->
  Process p ->
  Bytes ->
  Deadline ->
  CancelToken ->
  <Exec p> Async <Clock, Exec p | e> (Result (ProcessError, Int) WriteResult)
parkWrite offset p bytes deadline token = match streamFd p 0
  Ok fd => deferThen (park deadline token [waitWrite fd]) (_ =>
    writeFrom offset p bytes deadline token)
  Err ProcessBusy => deferThen (park deadline token []) (_ =>
    writeFrom offset p bytes deadline token)
  Err err => deferPure (Err (err, offset))

{- | Reads `stream` to its end and answers everything it held.

   `limit` is the most bytes kept: when the child writes more, reading
   stops and the answer is `DrainLimited` with the first `limit` bytes,
   with the rest left in the pipe. A limit of zero or less stops at the
   first byte, and `None` keeps everything. A drain that stops early
   answers the bytes read before it stopped.

   To run a child and collect its output, start it with standard output
   and standard error piped, drain each stream in a task of its own
   (`async.scope.spawnTask`), and `waitUntil` it: a child that fills a pipe
   nobody reads waits for ever. -}
export
drainUntil : Process p ->
  OutputStream ->
  Option Int ->
  Deadline ->
  CancelToken ->
  Async <Clock, Exec p | e> (Result ProcessError DrainResult)
drainUntil p stream limit deadline token = go 0 []
  where
    go kept chunks = deferThen (readUntil
      p
      stream
      (drainChunk limit kept)
      deadline
      token) (got => match got
      Err err => deferPure (Err err)
      Ok (Read bytes) => match limit
        Some most if kept + B.length bytes > most =>
          deferPure
            (Ok (DrainLimited (B.take (max 0 most) (joined (bytes :: chunks)))))
        _ => go (kept + B.length bytes) (bytes :: chunks)
      Ok EndOfStream => deferPure (Ok (Drained (joined chunks)))
      Ok ReadTimedOut => deferPure (Ok (DrainTimedOut (joined chunks)))
      Ok ReadCancelled => deferPure (Ok (DrainCancelled (joined chunks))))

-- The chunks of a drain, held newest first, as one byte string.
joined : List Bytes -> Bytes
joined chunks = B.concat (reverse chunks)

-- The most one read of a drain asks for: a byte past the limit, so that a
-- child writing exactly `limit` bytes is told from one writing more.
drainChunk : Option Int -> Int -> Int
drainChunk None _ = 65536
drainChunk (Some most) kept = min 65536 (max 1 (most - kept + 1))

-- # Waiting and stopping

{- | Waits for the child to exit.

   Only the child itself is waited for. Processes it started may outlive
   it. -}
export
waitUntil : Process p ->
  Deadline ->
  CancelToken ->
  Async <Clock, Exec p | e> (Result ProcessError WaitResult)
waitUntil p deadline token = waitBounded p deadline [] token

waitBounded : Process p ->
  Deadline ->
  List Deadline ->
  CancelToken ->
  Async <Clock, Exec p | e> (Result ProcessError WaitResult)
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
waitBounded p deadline limits token =
  deferThen
    (attempt (_ => match stop deadline token
      Some True => deferPure (Ok WaitCancelled)
      Some False => deferPure (Ok WaitTimedOut)
      None =>
        if any Deadline.expiredNow limits then
          deferPure (Ok WaitTimedOut)
        else match pollExit p
          Ok (Some status) => deferPure (Ok (ChildExited status))
          Ok None | Err ProcessBusy => deferThen (park
            deadline
            token
            (exitWaits p ++ map Deadline.wait limits)) (_ =>
            waitBounded p deadline limits token)
          Err err => deferPure (Err err)))
    identity

-- The child's own descriptor reads as ready when it exits, so a parked wait
-- wakes then and not at its next tick. The tick is what is left for a child
-- whose descriptor cannot be had.
exitWaits : Process p -> <Exec p> List (Wait <Clock | e>)
exitWaits p = match exitFd p
  Ok fd => [waitRead fd]
  Err _ => []

-- # Launching

{- | What became of a launch that was stopped before it finished.

   `LaunchStopped` means nothing is left to clean up. `LaunchCleanupPending`
   hands back the ticket of a child that may still exist, with the error
   that interrupted the cleanup when there was one. Keep the ticket and
   pass it to `process.abortStart` until that reports the launch settled.
   `LaunchCleanupFailed` is final, and carries the error the launch ended
   with. -}
public export data LaunchStop ticket =
  | LaunchStopped
  | LaunchCleanupPending ticket (Option ProcessError)
  | LaunchCleanupFailed ProcessError

{- | How `startUntil` ended: `Started` with the running process, or the
   reason it stopped early together with what became of the launch. -}
public export data StartResult process ticket =
  | Started process
  | StartTimedOut (LaunchStop ticket)
  | StartCancelled (LaunchStop ticket)

{- | Starts `program`, parking until the child is running.

   The parking form of `process.start`. When the deadline passes or the
   token is cancelled first, the launch is aborted, and the result says
   whether that finished. An `Err` is a launch that failed on its own, as
   `process.start` reports it.

   A task cancelled while it waits here, by an `async.timeout` or
   `async.until` around it, aborts the launch before it ends, so the child
   does not run on without an owner.

   Any number of tasks may be starting a program at one time. The runtime
   queues a few launches at once, and a call that finds the queue full
   parks until there is room. -}
export
startUntil : (program : String) ->
  SpawnOptions ->
  Deadline ->
  CancelToken ->
  Async <Clock, Exec program | e> (Result (StartError (LaunchTicket program)) (StartResult (Process program) (LaunchTicket program)))
startUntil program opts deadline token = deferMap (mapErr (startErrorWith (launchPaths program opts))) (go 0)
  where
    go looks =
      deferThen
        (attempt (_ => match stop deadline token
          Some True => deferPure (Ok (StartCancelled LaunchStopped))
          Some False => deferPure (Ok (StartTimedOut LaunchStopped))
          None => match submit program opts
            Ok ticket => startPoll ticket deadline token
            Err ProcessBusy | Err SubmissionQueueFull => deferThen (parkFor
              (launchNap looks)
              deadline
              token
              []) (_ =>
              go (looks + 1))
            Err err => deferPure (Err (StartRejected err))))
        identity

-- [e] with [f] applied to the error it carries.
startErrorWith : (ProcessError -> ProcessError) -> StartError t -> StartError t
startErrorWith f (StartRejected e) = StartRejected (f e)
startErrorWith f (StartCleanupPending e ticket) =
  StartCleanupPending (f e) ticket

startPoll : LaunchTicket p ->
  Deadline ->
  CancelToken ->
  Async <Clock, Exec p | e> (Result (StartError (LaunchTicket p)) (StartResult (Process p) (LaunchTicket p)))
startPoll ticket deadline token =
  onCancel (startPollFrom 0 ticket deadline token) (abandonLaunch 0 ticket)

-- Ends a launch whose task was cancelled while it waited for the child.  The
-- task holds the only ticket, so nothing else could stop the child.
-- `abortStart` answers `LaunchPending` until the child has been collected, and
-- never `LaunchStarted` for a launch that had not handed over its process.
abandonLaunch : Int -> LaunchTicket p -> Async <Clock, Exec p | e> Unit
abandonLaunch looks ticket =
  deferThen
    (liftIO (_ => match abortStart ticket
      Ok LaunchPending | Err ProcessBusy => deferThen (sleep
        (launchNap looks)) (_ =>
        abandonLaunch (looks + 1) ticket)
      _ => deferPure ()))
    identity

-- `startPoll` on look number `looks` at the launch.
startPollFrom : Int ->
  LaunchTicket p ->
  Deadline ->
  CancelToken ->
  Async <Clock, Exec p | e> (Result (StartError (LaunchTicket p)) (StartResult (Process p) (LaunchTicket p)))
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
startPollFrom looks ticket deadline token =
  deferThen
    (attempt (_ => match stop deadline token
      Some True => deferPure (Ok (StartCancelled (stopLaunch ticket)))
      Some False => deferPure (Ok (StartTimedOut (stopLaunch ticket)))
      None => match checkStart ticket
        Ok (LaunchStarted p) => deferPure (Ok (Started p))
        Ok LaunchPending | Err ProcessBusy => deferThen (parkFor
          (launchNap looks)
          deadline
          token
          []) (_ =>
          startPollFrom (looks + 1) ticket deadline token)
        Ok (LaunchFailed err) => deferPure (Err (StartRejected err))
        Ok LaunchAborted => deferPure (Err (StartRejected LaunchCancelled))
        Err err => deferPure (Err (StartCleanupPending err ticket))))
    identity

stopLaunch : LaunchTicket p -> <Exec p> LaunchStop (LaunchTicket p)
stopLaunch ticket = match abortStart ticket
  Ok LaunchAborted => LaunchStopped
  Ok (LaunchFailed err) => LaunchCleanupFailed err
  Ok LaunchPending => LaunchCleanupPending ticket None
  Ok (LaunchStarted _) => LaunchCleanupPending ticket None
  Err ProcessBusy => LaunchCleanupPending ticket None
  Err err => LaunchCleanupPending ticket (Some err)

{- | How `terminateUntil` ended.

   `Stopped` means the child exited after being asked to. `Killed` means it
   had to be killed. Both carry its exit status. `KillTimedOut` means it was
   still running when the deadline passed, so the caller still owns the
   process. -}
public export data StopResult =
  | Stopped ExitStatus
  | Killed ExitStatus
  | KillTimedOut
  deriving (Eq, Debug)

{- | Stops the child: asks it to exit, waits up to `grace`, and kills it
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
   is stopping a child that has already been collected. -}
export
terminateUntil : Process p ->
  Duration ->
  Deadline ->
  Async <Clock, Exec p | e> (Result ProcessError StopResult)
terminateUntil p grace deadline = shield (stopOrKill p grace deadline)

stopOrKill : Process p ->
  Duration ->
  Deadline ->
  Async <Clock, Exec p | e> (Result ProcessError StopResult)
stopOrKill p grace deadline =
  if toMillis grace <= 0 then
    killStage p deadline
  else
    stopStage
      p
      Terminate
      (Deadline.after grace)
      [deadline]
      Stopped
      (killStage p deadline)

killStage : Process p ->
  Deadline ->
  Async <Clock, Exec p | e> (Result ProcessError StopResult)
killStage p deadline =
  stopStage
    p
    Kill
    (deferPure deadline)
    []
    Killed
    (deferThen (settleExit p) (settled => match settled
      Ok (Some status) => deferPure (Ok (Killed status))
      Ok None => deferPure (Ok KillTimedOut)
      Err err => deferPure (Err err)))

-- SIGKILL takes effect asynchronously, and a loaded machine can delay the
-- exit by far more than a fixed short sleep. After the deadline has passed
-- the child is waited for up to this long, and the wait ends at the first
-- poll that sees it exit.
killSettle : Duration
killSettle = millis 1000

settleExit : Process p ->
  Async <Clock, Exec p | e> (Result ProcessError (Option ExitStatus))
settleExit p = deferThen (Deadline.after
  killSettle) (settle => deferThen (waitBounded
  p
  settle
  []
  CancelToken.never) (waited => match waited
  Ok (ChildExited status) => deferPure (Ok (Some status))
  Ok _ => deferPure (Ok None)
  Err err => deferPure (Err err)))

stopStage : Process p ->
  ProcessSignal ->
  Async <Clock, Exec p | e> Deadline ->
  List Deadline ->
  (ExitStatus -> StopResult) ->
  Async <Clock, Exec p | e> (Result ProcessError StopResult) ->
  Async <Clock, Exec p | e> (Result ProcessError StopResult)
stopStage p sig mkDeadline limits done unfinished = deferThen (liftIO (_ =>
  signal p sig)) (sent => match sent
  Err err => deferPure (Err err)
  Ok _ => deferThen mkDeadline (waitOn => deferThen (waitBounded
    p
    waitOn
    limits
    CancelToken.never) (waited => match waited
    Ok (ChildExited status) => deferPure (Ok (done status))
    Ok _ => unfinished
    Err err => deferPure (Err err))))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "attempt" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "onCancel" false) (mem "shield" false) (mem "sleep" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("process") ((mem "ProcessError" true) (mem "OutputStream" false) (mem "outputStreamCode" false) (mem "ExitStatus" false) (mem "tryRead" false) (mem "tryWrite" false) (mem "streamFd" false) (mem "exitFd" false) (mem "pollExit" false) (mem "SpawnOptions" false) (mem "StartError" true) (mem "LaunchProgress" true) (mem "submit" false) (mem "checkStart" false) (mem "abortStart" false) (mem "ProcessSignal" true) (mem "signal" false) (mem "launchPaths" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "millis" false) (mem "toMillis" false))))
(DData Public "ReadResult" () ((variant "Read" (ConPos (TyCon "Bytes"))) (variant "EndOfStream" (ConPos)) (variant "ReadTimedOut" (ConPos)) (variant "ReadCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ReadResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Read" (PVar "$der$a0")) (PCon "Read" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "EndOfStream") (PCon "EndOfStream")) () (EVar "True")) (arm (PTuple (PCon "ReadTimedOut") (PCon "ReadTimedOut")) () (EVar "True")) (arm (PTuple (PCon "ReadCancelled") (PCon "ReadCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ReadResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Read" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Read ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "EndOfStream") () (ELit (LString "EndOfStream"))) (arm (PCon "ReadTimedOut") () (ELit (LString "ReadTimedOut"))) (arm (PCon "ReadCancelled") () (ELit (LString "ReadCancelled")))))))
(DData Public "DrainResult" () ((variant "Drained" (ConPos (TyCon "Bytes"))) (variant "DrainLimited" (ConPos (TyCon "Bytes"))) (variant "DrainTimedOut" (ConPos (TyCon "Bytes"))) (variant "DrainCancelled" (ConPos (TyCon "Bytes")))) ())
(DImpl true "Eq" ((TyCon "DrainResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Drained" (PVar "$der$a0")) (PCon "Drained" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DrainLimited" (PVar "$der$a0")) (PCon "DrainLimited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DrainTimedOut" (PVar "$der$a0")) (PCon "DrainTimedOut" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DrainCancelled" (PVar "$der$a0")) (PCon "DrainCancelled" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DrainResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Drained" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DrainLimited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DrainTimedOut" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DrainTimedOut ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DrainCancelled" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DrainCancelled ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "WriteResult" () ((variant "Written" (ConPos (TyCon "Int"))) (variant "WriteTimedOut" (ConPos (TyCon "Int"))) (variant "WriteCancelled" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "WriteResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Written" (PVar "$der$a0")) (PCon "Written" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WriteTimedOut" (PVar "$der$a0")) (PCon "WriteTimedOut" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WriteCancelled" (PVar "$der$a0")) (PCon "WriteCancelled" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WriteResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Written" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Written ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WriteTimedOut" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WriteTimedOut ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WriteCancelled" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WriteCancelled ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "WaitResult" () ((variant "ChildExited" (ConPos (TyCon "ExitStatus"))) (variant "WaitTimedOut" (ConPos)) (variant "WaitCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyCon "WaitResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ChildExited" (PVar "$der$a0")) (PCon "ChildExited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WaitTimedOut") (PCon "WaitTimedOut")) () (EVar "True")) (arm (PTuple (PCon "WaitCancelled") (PCon "WaitCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WaitResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ChildExited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ChildExited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WaitTimedOut") () (ELit (LString "WaitTimedOut"))) (arm (PCon "WaitCancelled") () (ELit (LString "WaitCancelled")))))))
(DTypeSig false "stop" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "stop" ((PVar "deadline") (PVar "token")) (EIf (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")) (EApp (EVar "Some") (EVar "True")) (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "False")) (EVar "None"))))
(DTypeSig false "park" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))
(DFunDef false "park" ((PVar "deadline") (PVar "token") (PVar "extra")) (EApp (EApp (EApp (EApp (EVar "parkFor") (EApp (EVar "millis") (ELit (LInt 10)))) (EVar "deadline")) (EVar "token")) (EVar "extra")))
(DTypeSig false "parkFor" (TyFun (TyCon "Duration") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))))
(DFunDef false "parkFor" ((PVar "nap") (PVar "deadline") (PVar "token") (PVar "extra")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Deadline.after") (EVar "nap"))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "::" (EApp (EVar "Deadline.wait") (EApp (EApp (EVar "min") (EVar "deadline")) (EVar "tick"))) (EBinOp "::" (EApp (EVar "CancelToken.wait") (EVar "token")) (EVar "extra")))))))
(DTypeSig false "launchNap" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "launchNap" ((PVar "looks")) (EIf (EBinOp "<" (EVar "looks") (ELit (LInt 50))) (EApp (EVar "millis") (ELit (LInt 1))) (EApp (EVar "millis") (ELit (LInt 10)))))
(DTypeSig true "readUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "ReadResult")))))))))
(DFunDef false "readUntil" ((PVar "p") (PVar "stream") (PVar "limit") (PVar "deadline") (PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "ReadCancelled")))) (arm (PCon "Some" (PCon "False")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "ReadTimedOut")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "tryRead") (EVar "p")) (EVar "stream")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "bytes"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EVar "EndOfStream") (EApp (EVar "Read") (EVar "bytes")))))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EApp (EApp (EApp (EVar "parkRead") (EVar "p")) (EVar "stream")) (EVar "limit")) (EVar "deadline")) (EVar "token"))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err")))))))))) (EVar "identity")))
(DTypeSig false "parkRead" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "ReadResult"))))))))))
(DFunDef false "parkRead" ((PVar "p") (PVar "stream") (PVar "limit") (PVar "deadline") (PVar "token")) (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (EApp (EVar "outputStreamCode") (EVar "stream"))) (arm (PCon "Ok" (PVar "fd")) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EListLit (EApp (EVar "waitRead") (EVar "fd"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "stream")) (EVar "limit")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "stream")) (EVar "limit")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))))
(DTypeSig true "writeUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "WriteResult"))))))))
(DFunDef false "writeUntil" ((PVar "p") (PVar "bytes") (PVar "deadline") (PVar "token")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (ELit (LInt 0))) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))
(DTypeSig false "writeFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "WriteResult")))))))))
(DFunDef false "writeFrom" ((PVar "offset") (PVar "p") (PVar "bytes") (PVar "deadline") (PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "lookWhen") (EBinOp "<" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes")))) (ELam (PWild) (EIf (EBinOp "==" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "Written") (EVar "offset")))) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteCancelled") (EVar "offset"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteTimedOut") (EVar "offset"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "tryWrite") (EVar "p")) (EVar "bytes")) (EVar "offset")) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset"))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EBinOp "+" (EVar "offset") (EVar "n"))) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EApp (EApp (EApp (EVar "parkWrite") (EVar "offset")) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (ETuple (EVar "err") (EVar "offset")))))))))))) (EVar "identity")))
(DTypeSig false "lookWhen" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "lookWhen" ((PVar "more") (PVar "act")) (EIf (EVar "more") (EApp (EVar "attempt") (EVar "act")) (EApp (EVar "liftIO") (EVar "act"))))
(DTypeSig false "parkWrite" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "WriteResult"))))))))))
(DFunDef false "parkWrite" ((PVar "offset") (PVar "p") (PVar "bytes") (PVar "deadline") (PVar "token")) (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (ELit (LInt 0))) (arm (PCon "Ok" (PVar "fd")) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EListLit (EApp (EVar "waitWrite") (EVar "fd"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EVar "offset")) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EVar "offset")) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (ETuple (EVar "err") (EVar "offset")))))))
(DTypeSig true "drainUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "DrainResult")))))))))
(DFunDef false "drainUntil" ((PVar "p") (PVar "stream") (PVar "limit") (PVar "deadline") (PVar "token")) (ELetGroup ((lgb "go" (clause ((PVar "kept") (PVar "chunks")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "stream")) (EApp (EApp (EVar "drainChunk") (EVar "limit")) (EVar "kept"))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "Ok" (PCon "Read" (PVar "bytes"))) () (EMatch (EVar "limit") (arm (PCon "Some" (PVar "most")) ((GBool (EBinOp ">" (EBinOp "+" (EVar "kept") (EApp (EVar "B.length") (EVar "bytes"))) (EVar "most")))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "DrainLimited") (EApp (EApp (EVar "B.take") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EVar "most"))) (EApp (EVar "joined") (EBinOp "::" (EVar "bytes") (EVar "chunks")))))))) (arm PWild () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "kept") (EApp (EVar "B.length") (EVar "bytes")))) (EBinOp "::" (EVar "bytes") (EVar "chunks")))))) (arm (PCon "Ok" (PCon "EndOfStream")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "Drained") (EApp (EVar "joined") (EVar "chunks")))))) (arm (PCon "Ok" (PCon "ReadTimedOut")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "DrainTimedOut") (EApp (EVar "joined") (EVar "chunks")))))) (arm (PCon "Ok" (PCon "ReadCancelled")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "DrainCancelled") (EApp (EVar "joined") (EVar "chunks")))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyCon "Bytes")))
(DFunDef false "joined" ((PVar "chunks")) (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "chunks"))))
(DTypeSig false "drainChunk" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "drainChunk" ((PCon "None") PWild) (ELit (LInt 65536)))
(DFunDef false "drainChunk" ((PCon "Some" (PVar "most")) (PVar "kept")) (EApp (EApp (EVar "min") (ELit (LInt 65536))) (EApp (EApp (EVar "max") (ELit (LInt 1))) (EBinOp "+" (EBinOp "-" (EVar "most") (EVar "kept")) (ELit (LInt 1))))))
(DTypeSig true "waitUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "WaitResult")))))))
(DFunDef false "waitUntil" ((PVar "p") (PVar "deadline") (PVar "token")) (EApp (EApp (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "deadline")) (EListLit)) (EVar "token")))
(DTypeSig false "waitBounded" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyApp (TyCon "List") (TyCon "Deadline")) (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "WaitResult"))))))))
(DFunDef false "waitBounded" ((PVar "p") (PVar "deadline") (PVar "limits") (PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "WaitCancelled")))) (arm (PCon "Some" (PCon "False")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "WaitTimedOut")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "any") (EVar "Deadline.expiredNow")) (EVar "limits")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "WaitTimedOut"))) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "ChildExited") (EVar "status"))))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EBinOp "++" (EApp (EVar "exitWaits") (EVar "p")) (EApp (EApp (EVar "map") (EVar "Deadline.wait")) (EVar "limits"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "deadline")) (EVar "limits")) (EVar "token"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))))))))) (EVar "identity")))
(DTypeSig false "exitWaits" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))))
(DFunDef false "exitWaits" ((PVar "p")) (EMatch (EApp (EVar "exitFd") (EVar "p")) (arm (PCon "Ok" (PVar "fd")) () (EListLit (EApp (EVar "waitRead") (EVar "fd")))) (arm (PCon "Err" PWild) () (EListLit))))
(DData Public "LaunchStop" ("ticket") ((variant "LaunchStopped" (ConPos)) (variant "LaunchCleanupPending" (ConPos (TyVar "ticket") (TyApp (TyCon "Option") (TyCon "ProcessError")))) (variant "LaunchCleanupFailed" (ConPos (TyCon "ProcessError")))) ())
(DData Public "StartResult" ("process" "ticket") ((variant "Started" (ConPos (TyVar "process"))) (variant "StartTimedOut" (ConPos (TyApp (TyCon "LaunchStop") (TyVar "ticket")))) (variant "StartCancelled" (ConPos (TyApp (TyCon "LaunchStop") (TyVar "ticket"))))) ())
(DTypeSig true "startUntil" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "program"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "program"))) (TyApp (TyCon "LaunchTicket") (TyVar "program"))))))))))
(DFunDef false "startUntil" ((PVar "program") (PVar "opts") (PVar "deadline") (PVar "token")) (ELetGroup ((lgb "go" (clause ((PVar "looks")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "StartCancelled") (EVar "LaunchStopped"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EVar "LaunchStopped"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "submit") (EVar "program")) (EVar "opts")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EApp (EVar "startPoll") (EVar "ticket")) (EVar "deadline")) (EVar "token"))) (arm (POr (PCon "Err" (PCon "ProcessBusy")) (PCon "Err" (PCon "SubmissionQueueFull"))) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "parkFor") (EApp (EVar "launchNap") (EVar "looks"))) (EVar "deadline")) (EVar "token")) (EListLit))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "looks") (ELit (LInt 1))))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "err"))))))))))) (EVar "identity"))))) (EApp (EApp (EVar "deferMap") (EApp (EVar "mapErr") (EApp (EVar "startErrorWith") (EApp (EApp (EVar "launchPaths") (EVar "program")) (EVar "opts"))))) (EApp (EVar "go") (ELit (LInt 0))))))
(DTypeSig false "startErrorWith" (TyFun (TyFun (TyCon "ProcessError") (TyCon "ProcessError")) (TyFun (TyApp (TyCon "StartError") (TyVar "t")) (TyApp (TyCon "StartError") (TyVar "t")))))
(DFunDef false "startErrorWith" ((PVar "f") (PCon "StartRejected" (PVar "e"))) (EApp (EVar "StartRejected") (EApp (EVar "f") (EVar "e"))))
(DFunDef false "startErrorWith" ((PVar "f") (PCon "StartCleanupPending" (PVar "e") (PVar "ticket"))) (EApp (EApp (EVar "StartCleanupPending") (EApp (EVar "f") (EVar "e"))) (EVar "ticket")))
(DTypeSig false "startPoll" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "LaunchTicket") (TyVar "p")))))))))
(DFunDef false "startPoll" ((PVar "ticket") (PVar "deadline") (PVar "token")) (EApp (EApp (EVar "onCancel") (EApp (EApp (EApp (EApp (EVar "startPollFrom") (ELit (LInt 0))) (EVar "ticket")) (EVar "deadline")) (EVar "token"))) (EApp (EApp (EVar "abandonLaunch") (ELit (LInt 0))) (EVar "ticket"))))
(DTypeSig false "abandonLaunch" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Unit")))))
(DFunDef false "abandonLaunch" ((PVar "looks") (PVar "ticket")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (POr (PCon "Ok" (PCon "LaunchPending")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "launchNap") (EVar "looks")))) (ELam (PWild) (EApp (EApp (EVar "abandonLaunch") (EBinOp "+" (EVar "looks") (ELit (LInt 1)))) (EVar "ticket"))))) (arm PWild () (EApp (EVar "deferPure") (ELit LUnit))))))) (EVar "identity")))
(DTypeSig false "startPollFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "LaunchTicket") (TyVar "p"))))))))))
(DFunDef false "startPollFrom" ((PVar "looks") (PVar "ticket") (PVar "deadline") (PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "StartCancelled") (EApp (EVar "stopLaunch") (EVar "ticket")))))) (arm (PCon "Some" (PCon "False")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EApp (EVar "stopLaunch") (EVar "ticket")))))) (arm (PCon "None") () (EMatch (EApp (EVar "checkStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchStarted" (PVar "p"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "Started") (EVar "p"))))) (arm (POr (PCon "Ok" (PCon "LaunchPending")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "parkFor") (EApp (EVar "launchNap") (EVar "looks"))) (EVar "deadline")) (EVar "token")) (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "startPollFrom") (EBinOp "+" (EVar "looks") (ELit (LInt 1)))) (EVar "ticket")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Ok" (PCon "LaunchFailed" (PVar "err"))) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "err"))))) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "LaunchCancelled"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "err")) (EVar "ticket"))))))))))) (EVar "identity")))
(DTypeSig false "stopLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyCon "LaunchStop") (TyApp (TyCon "LaunchTicket") (TyVar "p"))))))
(DFunDef false "stopLaunch" ((PVar "ticket")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EVar "LaunchStopped")) (arm (PCon "Ok" (PCon "LaunchFailed" (PVar "err"))) () (EApp (EVar "LaunchCleanupFailed") (EVar "err"))) (arm (PCon "Ok" (PCon "LaunchPending")) () (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))) (arm (PCon "Ok" (PCon "LaunchStarted" PWild)) () (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EApp (EVar "Some") (EVar "err"))))))
(DData Public "StopResult" () ((variant "Stopped" (ConPos (TyCon "ExitStatus"))) (variant "Killed" (ConPos (TyCon "ExitStatus"))) (variant "KillTimedOut" (ConPos))) ())
(DImpl true "Eq" ((TyCon "StopResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Stopped" (PVar "$der$a0")) (PCon "Stopped" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Killed" (PVar "$der$a0")) (PCon "Killed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "KillTimedOut") (PCon "KillTimedOut")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "StopResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Stopped" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Stopped ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Killed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Killed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "KillTimedOut") () (ELit (LString "KillTimedOut")))))))
(DTypeSig true "terminateUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Duration") (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")))))))
(DFunDef false "terminateUntil" ((PVar "p") (PVar "grace") (PVar "deadline")) (EApp (EVar "shield") (EApp (EApp (EApp (EVar "stopOrKill") (EVar "p")) (EVar "grace")) (EVar "deadline"))))
(DTypeSig false "stopOrKill" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Duration") (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")))))))
(DFunDef false "stopOrKill" ((PVar "p") (PVar "grace") (PVar "deadline")) (EIf (EBinOp "<=" (EApp (EVar "toMillis") (EVar "grace")) (ELit (LInt 0))) (EApp (EApp (EVar "killStage") (EVar "p")) (EVar "deadline")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stopStage") (EVar "p")) (EVar "Terminate")) (EApp (EVar "Deadline.after") (EVar "grace"))) (EListLit (EVar "deadline"))) (EVar "Stopped")) (EApp (EApp (EVar "killStage") (EVar "p")) (EVar "deadline")))))
(DTypeSig false "killStage" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))))))
(DFunDef false "killStage" ((PVar "p") (PVar "deadline")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stopStage") (EVar "p")) (EVar "Kill")) (EApp (EVar "deferPure") (EVar "deadline"))) (EListLit)) (EVar "Killed")) (EApp (EApp (EVar "deferThen") (EApp (EVar "settleExit") (EVar "p"))) (ELam ((PVar "settled")) (EMatch (EVar "settled") (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "Killed") (EVar "status"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "KillTimedOut")))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err")))))))))
(DTypeSig false "killSettle" (TyCon "Duration"))
(DFunDef false "killSettle" () (EApp (EVar "millis") (ELit (LInt 1000))))
(DTypeSig false "settleExit" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "ExitStatus"))))))
(DFunDef false "settleExit" ((PVar "p")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Deadline.after") (EVar "killSettle"))) (ELam ((PVar "settle")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "settle")) (EListLit)) (EVar "CancelToken.never"))) (ELam ((PVar "waited")) (EMatch (EVar "waited") (arm (PCon "Ok" (PCon "ChildExited" (PVar "status"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "status"))))) (arm (PCon "Ok" PWild) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "None")))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))))))))
(DTypeSig false "stopStage" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "ProcessSignal") (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Deadline")) (TyFun (TyApp (TyCon "List") (TyCon "Deadline")) (TyFun (TyFun (TyCon "ExitStatus") (TyCon "StopResult")) (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))))))))))
(DFunDef false "stopStage" ((PVar "p") (PVar "sig") (PVar "mkDeadline") (PVar "limits") (PVar "done") (PVar "unfinished")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "sig"))))) (ELam ((PVar "sent")) (EMatch (EVar "sent") (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "deferThen") (EVar "mkDeadline")) (ELam ((PVar "waitOn")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "waitOn")) (EVar "limits")) (EVar "CancelToken.never"))) (ELam ((PVar "waited")) (EMatch (EVar "waited") (arm (PCon "Ok" (PCon "ChildExited" (PVar "status"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "done") (EVar "status"))))) (arm (PCon "Ok" PWild) () (EVar "unfinished")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "attempt" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "onCancel" false) (mem "shield" false) (mem "sleep" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("process") ((mem "ProcessError" true) (mem "OutputStream" false) (mem "outputStreamCode" false) (mem "ExitStatus" false) (mem "tryRead" false) (mem "tryWrite" false) (mem "streamFd" false) (mem "exitFd" false) (mem "pollExit" false) (mem "SpawnOptions" false) (mem "StartError" true) (mem "LaunchProgress" true) (mem "submit" false) (mem "checkStart" false) (mem "abortStart" false) (mem "ProcessSignal" true) (mem "signal" false) (mem "launchPaths" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "millis" false) (mem "toMillis" false))))
(DData Public "ReadResult" () ((variant "Read" (ConPos (TyCon "Bytes"))) (variant "EndOfStream" (ConPos)) (variant "ReadTimedOut" (ConPos)) (variant "ReadCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ReadResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Read" (PVar "$der$a0")) (PCon "Read" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "EndOfStream") (PCon "EndOfStream")) () (EVar "True")) (arm (PTuple (PCon "ReadTimedOut") (PCon "ReadTimedOut")) () (EVar "True")) (arm (PTuple (PCon "ReadCancelled") (PCon "ReadCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ReadResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Read" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Read ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "EndOfStream") () (ELit (LString "EndOfStream"))) (arm (PCon "ReadTimedOut") () (ELit (LString "ReadTimedOut"))) (arm (PCon "ReadCancelled") () (ELit (LString "ReadCancelled")))))))
(DData Public "DrainResult" () ((variant "Drained" (ConPos (TyCon "Bytes"))) (variant "DrainLimited" (ConPos (TyCon "Bytes"))) (variant "DrainTimedOut" (ConPos (TyCon "Bytes"))) (variant "DrainCancelled" (ConPos (TyCon "Bytes")))) ())
(DImpl true "Eq" ((TyCon "DrainResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Drained" (PVar "$der$a0")) (PCon "Drained" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DrainLimited" (PVar "$der$a0")) (PCon "DrainLimited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DrainTimedOut" (PVar "$der$a0")) (PCon "DrainTimedOut" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DrainCancelled" (PVar "$der$a0")) (PCon "DrainCancelled" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DrainResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Drained" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DrainLimited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DrainTimedOut" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DrainTimedOut ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DrainCancelled" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DrainCancelled ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "WriteResult" () ((variant "Written" (ConPos (TyCon "Int"))) (variant "WriteTimedOut" (ConPos (TyCon "Int"))) (variant "WriteCancelled" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "WriteResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Written" (PVar "$der$a0")) (PCon "Written" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WriteTimedOut" (PVar "$der$a0")) (PCon "WriteTimedOut" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WriteCancelled" (PVar "$der$a0")) (PCon "WriteCancelled" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WriteResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Written" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Written ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WriteTimedOut" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WriteTimedOut ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WriteCancelled" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "WriteCancelled ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "WaitResult" () ((variant "ChildExited" (ConPos (TyCon "ExitStatus"))) (variant "WaitTimedOut" (ConPos)) (variant "WaitCancelled" (ConPos))) ())
(DImpl true "Eq" ((TyCon "WaitResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ChildExited" (PVar "$der$a0")) (PCon "ChildExited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "WaitTimedOut") (PCon "WaitTimedOut")) () (EVar "True")) (arm (PTuple (PCon "WaitCancelled") (PCon "WaitCancelled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "WaitResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ChildExited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ChildExited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "WaitTimedOut") () (ELit (LString "WaitTimedOut"))) (arm (PCon "WaitCancelled") () (ELit (LString "WaitCancelled")))))))
(DTypeSig false "stop" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Option") (TyCon "Bool"))))))
(DFunDef false "stop" ((PVar "deadline") (PVar "token")) (EIf (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")) (EApp (EVar "Some") (EVar "True")) (EIf (EApp (EVar "Deadline.expiredNow") (EVar "deadline")) (EApp (EVar "Some") (EVar "False")) (EVar "None"))))
(DTypeSig false "park" (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))
(DFunDef false "park" ((PVar "deadline") (PVar "token") (PVar "extra")) (EApp (EApp (EApp (EApp (EVar "parkFor") (EApp (EVar "millis") (ELit (LInt 10)))) (EVar "deadline")) (EVar "token")) (EVar "extra")))
(DTypeSig false "parkFor" (TyFun (TyCon "Duration") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))))
(DFunDef false "parkFor" ((PVar "nap") (PVar "deadline") (PVar "token") (PVar "extra")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Deadline.after") (EVar "nap"))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "::" (EApp (EVar "Deadline.wait") (EApp (EApp (EMethodRef "min") (EVar "deadline")) (EVar "tick"))) (EBinOp "::" (EApp (EVar "CancelToken.wait") (EVar "token")) (EVar "extra")))))))
(DTypeSig false "launchNap" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "launchNap" ((PVar "looks")) (EIf (EBinOp "<" (EVar "looks") (ELit (LInt 50))) (EApp (EVar "millis") (ELit (LInt 1))) (EApp (EVar "millis") (ELit (LInt 10)))))
(DTypeSig true "readUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "ReadResult")))))))))
(DFunDef false "readUntil" ((PVar "p") (PVar "stream") (PVar "limit") (PVar "deadline") (PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "ReadCancelled")))) (arm (PCon "Some" (PCon "False")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "ReadTimedOut")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "tryRead") (EVar "p")) (EVar "stream")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "bytes"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EIf (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))) (EVar "EndOfStream") (EApp (EVar "Read") (EVar "bytes")))))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EApp (EApp (EApp (EVar "parkRead") (EVar "p")) (EVar "stream")) (EVar "limit")) (EVar "deadline")) (EVar "token"))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err")))))))))) (EVar "identity")))
(DTypeSig false "parkRead" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "ReadResult"))))))))))
(DFunDef false "parkRead" ((PVar "p") (PVar "stream") (PVar "limit") (PVar "deadline") (PVar "token")) (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (EApp (EVar "outputStreamCode") (EVar "stream"))) (arm (PCon "Ok" (PVar "fd")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EListLit (EApp (EVar "waitRead") (EVar "fd"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "stream")) (EVar "limit")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "stream")) (EVar "limit")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))))
(DTypeSig true "writeUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "WriteResult"))))))))
(DFunDef false "writeUntil" ((PVar "p") (PVar "bytes") (PVar "deadline") (PVar "token")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (ELit (LInt 0))) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))
(DTypeSig false "writeFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "WriteResult")))))))))
(DFunDef false "writeFrom" ((PVar "offset") (PVar "p") (PVar "bytes") (PVar "deadline") (PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "lookWhen") (EBinOp "<" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes")))) (ELam (PWild) (EIf (EBinOp "==" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "Written") (EVar "offset")))) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteCancelled") (EVar "offset"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "WriteTimedOut") (EVar "offset"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "tryWrite") (EVar "p")) (EVar "bytes")) (EVar "offset")) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset"))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EBinOp "+" (EVar "offset") (EVar "n"))) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EApp (EApp (EApp (EVar "parkWrite") (EVar "offset")) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (ETuple (EVar "err") (EVar "offset")))))))))))) (EVar "identity")))
(DTypeSig false "lookWhen" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")))))
(DFunDef false "lookWhen" ((PVar "more") (PVar "act")) (EIf (EVar "more") (EApp (EVar "attempt") (EVar "act")) (EApp (EVar "liftIO") (EVar "act"))))
(DTypeSig false "parkWrite" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "WriteResult"))))))))))
(DFunDef false "parkWrite" ((PVar "offset") (PVar "p") (PVar "bytes") (PVar "deadline") (PVar "token")) (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (ELit (LInt 0))) (arm (PCon "Ok" (PVar "fd")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EListLit (EApp (EVar "waitWrite") (EVar "fd"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EVar "offset")) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "writeFrom") (EVar "offset")) (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (ETuple (EVar "err") (EVar "offset")))))))
(DTypeSig true "drainUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "DrainResult")))))))))
(DFunDef false "drainUntil" ((PVar "p") (PVar "stream") (PVar "limit") (PVar "deadline") (PVar "token")) (ELetGroup ((lgb "go" (clause ((PVar "kept") (PVar "chunks")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "stream")) (EApp (EApp (EVar "drainChunk") (EVar "limit")) (EVar "kept"))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "Ok" (PCon "Read" (PVar "bytes"))) () (EMatch (EVar "limit") (arm (PCon "Some" (PVar "most")) ((GBool (EBinOp ">" (EBinOp "+" (EVar "kept") (EApp (EVar "B.length") (EVar "bytes"))) (EVar "most")))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "DrainLimited") (EApp (EApp (EVar "B.take") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EVar "most"))) (EApp (EVar "joined") (EBinOp "::" (EVar "bytes") (EVar "chunks")))))))) (arm PWild () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "kept") (EApp (EVar "B.length") (EVar "bytes")))) (EBinOp "::" (EVar "bytes") (EVar "chunks")))))) (arm (PCon "Ok" (PCon "EndOfStream")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "Drained") (EApp (EVar "joined") (EVar "chunks")))))) (arm (PCon "Ok" (PCon "ReadTimedOut")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "DrainTimedOut") (EApp (EVar "joined") (EVar "chunks")))))) (arm (PCon "Ok" (PCon "ReadCancelled")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "DrainCancelled") (EApp (EVar "joined") (EVar "chunks")))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyCon "Bytes")))
(DFunDef false "joined" ((PVar "chunks")) (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "chunks"))))
(DTypeSig false "drainChunk" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "drainChunk" ((PCon "None") PWild) (ELit (LInt 65536)))
(DFunDef false "drainChunk" ((PCon "Some" (PVar "most")) (PVar "kept")) (EApp (EApp (EMethodRef "min") (ELit (LInt 65536))) (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EBinOp "+" (EBinOp "-" (EVar "most") (EVar "kept")) (ELit (LInt 1))))))
(DTypeSig true "waitUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "WaitResult")))))))
(DFunDef false "waitUntil" ((PVar "p") (PVar "deadline") (PVar "token")) (EApp (EApp (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "deadline")) (EListLit)) (EVar "token")))
(DTypeSig false "waitBounded" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyApp (TyCon "List") (TyCon "Deadline")) (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "WaitResult"))))))))
(DFunDef false "waitBounded" ((PVar "p") (PVar "deadline") (PVar "limits") (PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "WaitCancelled")))) (arm (PCon "Some" (PCon "False")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "WaitTimedOut")))) (arm (PCon "None") () (EIf (EApp (EApp (EDictApp "any") (EVar "Deadline.expiredNow")) (EVar "limits")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "WaitTimedOut"))) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "ChildExited") (EVar "status"))))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "park") (EVar "deadline")) (EVar "token")) (EBinOp "++" (EApp (EVar "exitWaits") (EVar "p")) (EApp (EApp (EMethodRef "map") (EVar "Deadline.wait")) (EVar "limits"))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "deadline")) (EVar "limits")) (EVar "token"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))))))))) (EVar "identity")))
(DTypeSig false "exitWaits" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))))
(DFunDef false "exitWaits" ((PVar "p")) (EMatch (EApp (EVar "exitFd") (EVar "p")) (arm (PCon "Ok" (PVar "fd")) () (EListLit (EApp (EVar "waitRead") (EVar "fd")))) (arm (PCon "Err" PWild) () (EListLit))))
(DData Public "LaunchStop" ("ticket") ((variant "LaunchStopped" (ConPos)) (variant "LaunchCleanupPending" (ConPos (TyVar "ticket") (TyApp (TyCon "Option") (TyCon "ProcessError")))) (variant "LaunchCleanupFailed" (ConPos (TyCon "ProcessError")))) ())
(DData Public "StartResult" ("process" "ticket") ((variant "Started" (ConPos (TyVar "process"))) (variant "StartTimedOut" (ConPos (TyApp (TyCon "LaunchStop") (TyVar "ticket")))) (variant "StartCancelled" (ConPos (TyApp (TyCon "LaunchStop") (TyVar "ticket"))))) ())
(DTypeSig true "startUntil" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "program"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "program"))) (TyApp (TyCon "LaunchTicket") (TyVar "program"))))))))))
(DFunDef false "startUntil" ((PVar "program") (PVar "opts") (PVar "deadline") (PVar "token")) (ELetGroup ((lgb "go" (clause ((PVar "looks")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "StartCancelled") (EVar "LaunchStopped"))))) (arm (PCon "Some" (PCon "False")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EVar "LaunchStopped"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "submit") (EVar "program")) (EVar "opts")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EApp (EVar "startPoll") (EVar "ticket")) (EVar "deadline")) (EVar "token"))) (arm (POr (PCon "Err" (PCon "ProcessBusy")) (PCon "Err" (PCon "SubmissionQueueFull"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "parkFor") (EApp (EVar "launchNap") (EVar "looks"))) (EVar "deadline")) (EVar "token")) (EListLit))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "looks") (ELit (LInt 1))))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "err"))))))))))) (EVar "identity"))))) (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "mapErr") (EApp (EVar "startErrorWith") (EApp (EApp (EVar "launchPaths") (EVar "program")) (EVar "opts"))))) (EApp (EVar "go") (ELit (LInt 0))))))
(DTypeSig false "startErrorWith" (TyFun (TyFun (TyCon "ProcessError") (TyCon "ProcessError")) (TyFun (TyApp (TyCon "StartError") (TyVar "t")) (TyApp (TyCon "StartError") (TyVar "t")))))
(DFunDef false "startErrorWith" ((PVar "f") (PCon "StartRejected" (PVar "e"))) (EApp (EVar "StartRejected") (EApp (EVar "f") (EVar "e"))))
(DFunDef false "startErrorWith" ((PVar "f") (PCon "StartCleanupPending" (PVar "e") (PVar "ticket"))) (EApp (EApp (EVar "StartCleanupPending") (EApp (EVar "f") (EVar "e"))) (EVar "ticket")))
(DTypeSig false "startPoll" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "LaunchTicket") (TyVar "p")))))))))
(DFunDef false "startPoll" ((PVar "ticket") (PVar "deadline") (PVar "token")) (EApp (EApp (EVar "onCancel") (EApp (EApp (EApp (EApp (EVar "startPollFrom") (ELit (LInt 0))) (EVar "ticket")) (EVar "deadline")) (EVar "token"))) (EApp (EApp (EVar "abandonLaunch") (ELit (LInt 0))) (EVar "ticket"))))
(DTypeSig false "abandonLaunch" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Unit")))))
(DFunDef false "abandonLaunch" ((PVar "looks") (PVar "ticket")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (POr (PCon "Ok" (PCon "LaunchPending")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "launchNap") (EVar "looks")))) (ELam (PWild) (EApp (EApp (EVar "abandonLaunch") (EBinOp "+" (EVar "looks") (ELit (LInt 1)))) (EVar "ticket"))))) (arm PWild () (EApp (EMethodRef "deferPure") (ELit LUnit))))))) (EVar "identity")))
(DTypeSig false "startPollFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "LaunchTicket") (TyVar "p"))))))))))
(DFunDef false "startPollFrom" ((PVar "looks") (PVar "ticket") (PVar "deadline") (PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "stop") (EVar "deadline")) (EVar "token")) (arm (PCon "Some" (PCon "True")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "StartCancelled") (EApp (EVar "stopLaunch") (EVar "ticket")))))) (arm (PCon "Some" (PCon "False")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EApp (EVar "stopLaunch") (EVar "ticket")))))) (arm (PCon "None") () (EMatch (EApp (EVar "checkStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchStarted" (PVar "p"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "Started") (EVar "p"))))) (arm (POr (PCon "Ok" (PCon "LaunchPending")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "parkFor") (EApp (EVar "launchNap") (EVar "looks"))) (EVar "deadline")) (EVar "token")) (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "startPollFrom") (EBinOp "+" (EVar "looks") (ELit (LInt 1)))) (EVar "ticket")) (EVar "deadline")) (EVar "token"))))) (arm (PCon "Ok" (PCon "LaunchFailed" (PVar "err"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "err"))))) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "LaunchCancelled"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "err")) (EVar "ticket"))))))))))) (EVar "identity")))
(DTypeSig false "stopLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyCon "LaunchStop") (TyApp (TyCon "LaunchTicket") (TyVar "p"))))))
(DFunDef false "stopLaunch" ((PVar "ticket")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EVar "LaunchStopped")) (arm (PCon "Ok" (PCon "LaunchFailed" (PVar "err"))) () (EApp (EVar "LaunchCleanupFailed") (EVar "err"))) (arm (PCon "Ok" (PCon "LaunchPending")) () (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))) (arm (PCon "Ok" (PCon "LaunchStarted" PWild)) () (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))) (arm (PCon "Err" (PVar "err")) () (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EApp (EVar "Some") (EVar "err"))))))
(DData Public "StopResult" () ((variant "Stopped" (ConPos (TyCon "ExitStatus"))) (variant "Killed" (ConPos (TyCon "ExitStatus"))) (variant "KillTimedOut" (ConPos))) ())
(DImpl true "Eq" ((TyCon "StopResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Stopped" (PVar "$der$a0")) (PCon "Stopped" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Killed" (PVar "$der$a0")) (PCon "Killed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "KillTimedOut") (PCon "KillTimedOut")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "StopResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Stopped" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Stopped ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Killed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Killed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "KillTimedOut") () (ELit (LString "KillTimedOut")))))))
(DTypeSig true "terminateUntil" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Duration") (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")))))))
(DFunDef false "terminateUntil" ((PVar "p") (PVar "grace") (PVar "deadline")) (EApp (EVar "shield") (EApp (EApp (EApp (EVar "stopOrKill") (EVar "p")) (EVar "grace")) (EVar "deadline"))))
(DTypeSig false "stopOrKill" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Duration") (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")))))))
(DFunDef false "stopOrKill" ((PVar "p") (PVar "grace") (PVar "deadline")) (EIf (EBinOp "<=" (EApp (EVar "toMillis") (EVar "grace")) (ELit (LInt 0))) (EApp (EApp (EVar "killStage") (EVar "p")) (EVar "deadline")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stopStage") (EVar "p")) (EVar "Terminate")) (EApp (EVar "Deadline.after") (EVar "grace"))) (EListLit (EVar "deadline"))) (EVar "Stopped")) (EApp (EApp (EVar "killStage") (EVar "p")) (EVar "deadline")))))
(DTypeSig false "killStage" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))))))
(DFunDef false "killStage" ((PVar "p") (PVar "deadline")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stopStage") (EVar "p")) (EVar "Kill")) (EApp (EMethodRef "deferPure") (EVar "deadline"))) (EListLit)) (EVar "Killed")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "settleExit") (EVar "p"))) (ELam ((PVar "settled")) (EMatch (EVar "settled") (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "Killed") (EVar "status"))))) (arm (PCon "Ok" (PCon "None")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "KillTimedOut")))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err")))))))))
(DTypeSig false "killSettle" (TyCon "Duration"))
(DFunDef false "killSettle" () (EApp (EVar "millis") (ELit (LInt 1000))))
(DTypeSig false "settleExit" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "ExitStatus"))))))
(DFunDef false "settleExit" ((PVar "p")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Deadline.after") (EVar "killSettle"))) (ELam ((PVar "settle")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "settle")) (EListLit)) (EVar "CancelToken.never"))) (ELam ((PVar "waited")) (EMatch (EVar "waited") (arm (PCon "Ok" (PCon "ChildExited" (PVar "status"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "status"))))) (arm (PCon "Ok" PWild) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "None")))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))))))))
(DTypeSig false "stopStage" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "ProcessSignal") (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Deadline")) (TyFun (TyApp (TyCon "List") (TyCon "Deadline")) (TyFun (TyFun (TyCon "ExitStatus") (TyCon "StopResult")) (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))))))))))
(DFunDef false "stopStage" ((PVar "p") (PVar "sig") (PVar "mkDeadline") (PVar "limits") (PVar "done") (PVar "unfinished")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "sig"))))) (ELam ((PVar "sent")) (EMatch (EVar "sent") (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EMethodRef "deferThen") (EVar "mkDeadline")) (ELam ((PVar "waitOn")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "waitOn")) (EVar "limits")) (EVar "CancelToken.never"))) (ELam ((PVar "waited")) (EMatch (EVar "waited") (arm (PCon "Ok" (PCon "ChildExited" (PVar "status"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "done") (EVar "status"))))) (arm (PCon "Ok" PWild) () (EVar "unfinished")) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))))))))))))
