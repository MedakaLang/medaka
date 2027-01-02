# META
source_lines=528
stages=DESUGAR,MARK
# SOURCE
{- | Child processes under the async scheduler: reads, writes, waits and
   launches that park the task until they finish.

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
   answer what it wrote before the limit. -}

import async.{
  Async, Wait, liftIO, attempt, awaitAny, checkpoint, waitRead, waitWrite,
  onCancel, shield, sleep
}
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

{- | How `drain` ended, with the bytes it read: `Drained` when the stream
   ended, or `DrainLimited` when the child wrote more than the limit. -}
-- A child that wrote more than the limit has not failed, so this is not a
-- `Result`: both cases are answers, and a caller matches on which.
-- lint-disable-next-line rule-clone-type
public export data DrainResult =
  | Drained Bytes
  | DrainLimited Bytes
  deriving (Eq, Debug)

-- # Parking

-- Parks until one of `extra` is ready, or for a tick when none is: nothing
-- the scheduler can poll becomes ready when a busy process is free again.
park : List (Wait <Clock | e>) -> Async <Clock | e> Unit
park extra = parkFor (millis 10) extra

-- `park` with the tick the caller chooses: how long the task sleeps when
-- nothing in `extra` wakes it first.
parkFor : Duration -> List (Wait <Clock | e>) -> Async <Clock | e> Unit
parkFor nap extra = deferThen (Deadline.after nap) (tick =>
  awaitAny (Deadline.wait tick :: extra))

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
   again for more. No bytes at all means the child closed the stream.
   `limit` must be from 1 to 65536. A read that is cut has consumed
   nothing. -}
export
read : Process p ->
  OutputStream ->
  Int ->
  Async <Clock, Exec p | e> (Result ProcessError Bytes)
read p stream limit =
  deferThen
    (attempt (_ => match tryRead p stream limit
      Ok (Some bytes) => deferPure (Ok bytes)
      Ok None | Err ProcessBusy => parkRead p stream limit
      Err err => deferPure (Err err)))
    identity

-- Parks until `stream` is readable, then reads again.
parkRead : Process p ->
  OutputStream ->
  Int ->
  <Exec p> Async <Clock, Exec p | e> (Result ProcessError Bytes)
parkRead p stream limit = match streamFd p (outputStreamCode stream)
  Ok fd => deferThen (park [waitRead fd]) (_ => read p stream limit)
  Err ProcessBusy => deferThen (park []) (_ => read p stream limit)
  Err err => deferPure (Err err)

{- | Writes as much of `bytes` as the child's standard input takes at once,
   parking until it takes some.

   The result is the number of bytes written, which may be fewer than
   given; `writeAll` is the form that writes everything. A write that is
   cut has written nothing. -}
export
write : Process p ->
  Bytes ->
  Async <Clock, Exec p | e> (Result ProcessError Int)
write p bytes = writeSome 0 p bytes

-- `write` of the bytes from `offset` on.
writeSome : Int ->
  Process p ->
  Bytes ->
  Async <Clock, Exec p | e> (Result ProcessError Int)
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
writeSome offset p bytes =
  deferThen
    (attempt (_ =>
      if offset >= B.length bytes then
        deferPure (Ok 0)
      else match tryWrite p bytes offset (B.length bytes - offset)
        Ok (Some n) => deferPure (Ok n)
        Ok None | Err ProcessBusy => parkWrite offset p bytes
        Err err => deferPure (Err err)))
    identity

-- Parks until the child's standard input is writable, then writes again.
parkWrite : Int ->
  Process p ->
  Bytes ->
  <Exec p> Async <Clock, Exec p | e> (Result ProcessError Int)
parkWrite offset p bytes = match streamFd p 0
  Ok fd => deferThen (park [waitWrite fd]) (_ => writeSome offset p bytes)
  Err ProcessBusy => deferThen (park []) (_ => writeSome offset p bytes)
  Err err => deferPure (Err err)

{- | Writes all of `bytes` to the child's standard input, parking whenever
   the pipe is full.

   A failed write reports how many bytes had gone out, in the second half
   of its `Err`. A write that has put every byte out answers `Ok`, also
   when the task was cancelled while the last of them went.

   A write that is cut part of the way has put some of the bytes out, and
   nothing says how many: the child holds part of a message. A caller that
   has to know writes with `write` in a loop of its own and counts. -}
export
writeAll : Process p ->
  Bytes ->
  Async <Clock, Exec p | e> (Result (ProcessError, Int) Unit)
writeAll p bytes = checkpoint (writeFrom 0 p bytes)

-- `writeAll` with the first `offset` bytes already written.  With nothing
-- left it answers in a step that tests nothing: the whole message has gone
-- out, and a task ended there would have its caller told that the write did
-- not happen.
writeFrom : Int ->
  Process p ->
  Bytes ->
  Async <Clock, Exec p | e> (Result (ProcessError, Int) Unit)
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
writeFrom offset p bytes =
  if offset >= B.length bytes then
    liftIO (_ => Ok ())
  else
    deferThen (writeSome offset p bytes) (wrote => match wrote
      Ok n => writeFrom (offset + n) p bytes
      Err err => deferPure (Err (err, offset)))

{- | Reads `stream` to its end and answers everything it held.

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
   nobody reads waits for ever. -}
export
drain : Process p ->
  OutputStream ->
  Option Int ->
  Async <Clock, Exec p | e> (Result ProcessError DrainResult)
drain p stream limit = go 0 []
  where
    go kept chunks = deferThen
      (read p stream (drainChunk limit kept))
      (got => match got
        Err err => deferPure (Err err)
        Ok bytes if B.length bytes == 0 =>
          deferPure (Ok (Drained (joined chunks)))
        Ok bytes => match limit
          Some most if kept + B.length bytes > most =>
            deferPure
              (Ok
                (DrainLimited (B.take (max 0 most) (joined (bytes :: chunks)))))
          _ => go (kept + B.length bytes) (bytes :: chunks))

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
   it. A wait that is cut leaves the child running. -}
export
wait : Process p -> Async <Clock, Exec p | e> (Result ProcessError ExitStatus)
wait p =
  deferThen
    (attempt (_ => match pollExit p
      Ok (Some status) => deferPure (Ok status)
      Ok None | Err ProcessBusy => deferThen (park (exitWaits p)) (_ => wait p)
      Err err => deferPure (Err err)))
    identity

-- Waits for the child to exit until one of `limits` passes: `None` is a
-- limit that passed first, asked before the child is.
waitBounded : Process p ->
  List Deadline ->
  Async <Clock, Exec p | e> (Result ProcessError (Option ExitStatus))
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
waitBounded p limits =
  deferThen
    (attempt (_ =>
      if any Deadline.expiredNow limits then
        deferPure (Ok None)
      else match pollExit p
        Ok (Some status) => deferPure (Ok (Some status))
        Ok None | Err ProcessBusy => deferThen
          (park (exitWaits p ++ map Deadline.wait limits))
          (_ => waitBounded p limits)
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

{- | Starts `program`, parking until the child is running.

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
   parks until there is room. -}
export
start : (program : String) ->
  SpawnOptions ->
  Async <Clock, Exec program | e> (Result (StartError (LaunchTicket program)) (Process program))
start program opts = deferMap (mapErr (startErrorWith (launchPaths program opts))) (go 0)
  where
    go looks =
      deferThen
        (attempt (_ => match submit program opts
          Ok ticket => startPoll ticket
          Err ProcessBusy | Err SubmissionQueueFull =>
            deferThen (parkFor (launchNap looks) []) (_ => go (looks + 1))
          Err err => deferPure (Err (StartRejected err))))
        identity

-- [e] with [f] applied to the error it carries.
startErrorWith : (ProcessError -> ProcessError) -> StartError t -> StartError t
startErrorWith f (StartRejected e) = StartRejected (f e)
startErrorWith f (StartCleanupPending e ticket) =
  StartCleanupPending (f e) ticket

startPoll : LaunchTicket p ->
  Async <Clock, Exec p | e> (Result (StartError (LaunchTicket p)) (Process p))
startPoll ticket = onCancel (startPollFrom 0 ticket) (abandonLaunch 0 ticket)

-- Ends a launch whose task was cancelled while it waited for the child.  The
-- task holds the only ticket, so nothing else could stop the child.
-- `abortStart` answers `LaunchPending` until the child has been collected, and
-- never `LaunchStarted` for a launch that had not handed over its process.
-- An abort that fails is asked again, since the child is not collected until
-- one succeeds, and given up after `abandonFailures` of them: a finalizer
-- that never ends would hold its task, and everything waiting for that, for
-- ever.  `failed` counts the failures alone, so a launch that was pending for
-- long has as many tries left as any other.
abandonLaunch : Int -> LaunchTicket p -> Async <Clock, Exec p | e> Unit
abandonLaunch failed ticket =
  deferThen
    (liftIO (_ => match abortStart ticket
      Ok LaunchPending | Err ProcessBusy =>
        deferThen (sleep (millis 1)) (_ => abandonLaunch failed ticket)
      Err _ if failed < abandonFailures =>
        deferThen (sleep (millis 10)) (_ => abandonLaunch (failed + 1) ticket)
      _ => deferPure ()))
    identity

-- How many failing aborts a launch is given, ten milliseconds apart: about
-- five seconds.
abandonFailures : Int
abandonFailures = 500

-- `startPoll` on look number `looks` at the launch.
startPollFrom : Int ->
  LaunchTicket p ->
  Async <Clock, Exec p | e> (Result (StartError (LaunchTicket p)) (Process p))
-- The loop is this function and not a `where`-local one: a local function
-- cannot carry a signature, and without one its effect row does not unify
-- with the open row declared here.
-- lint-disable-next-line rule-threaded-invariant
startPollFrom looks ticket =
  deferThen
    (attempt (_ => match checkStart ticket
      Ok (LaunchStarted p) => deferPure (Ok p)
      Ok LaunchPending | Err ProcessBusy => deferThen
        (parkFor (launchNap looks) [])
        (_ => startPollFrom (looks + 1) ticket)
      Ok (LaunchFailed err) => deferPure (Err (StartRejected err))
      Ok LaunchAborted => deferPure (Err (StartRejected LaunchCancelled))
      Err err => deferPure (Err (StartCleanupPending err ticket))))
    identity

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
   is not always immediate. A stop is cleanup, and is not itself cut with
   the task that asked for it: its limits are its own. A child started with
   `process.OwnGroup`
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
settleExit p =
  deferThen (Deadline.after killSettle) (settle => waitBounded p [settle])

stopStage : Process p ->
  ProcessSignal ->
  Async <Clock, Exec p | e> Deadline ->
  List Deadline ->
  (ExitStatus -> StopResult) ->
  Async <Clock, Exec p | e> (Result ProcessError StopResult) ->
  Async <Clock, Exec p | e> (Result ProcessError StopResult)
stopStage p sig mkDeadline limits done unfinished = deferThen
  (liftIO (_ => signal p sig))
  (sent => match sent
    Err err => deferPure (Err err)
    Ok _ => deferThen
      mkDeadline
      (waitOn => deferThen
        (waitBounded p (waitOn :: limits))
        (waited => match waited
          Ok (Some status) => deferPure (Ok (done status))
          Ok None => unfinished
          Err err => deferPure (Err err))))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "attempt" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "onCancel" false) (mem "shield" false) (mem "sleep" false))))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("process") ((mem "ProcessError" true) (mem "OutputStream" false) (mem "outputStreamCode" false) (mem "ExitStatus" false) (mem "tryRead" false) (mem "tryWrite" false) (mem "streamFd" false) (mem "exitFd" false) (mem "pollExit" false) (mem "SpawnOptions" false) (mem "StartError" true) (mem "LaunchProgress" true) (mem "submit" false) (mem "checkStart" false) (mem "abortStart" false) (mem "ProcessSignal" true) (mem "signal" false) (mem "launchPaths" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "millis" false) (mem "toMillis" false))))
(DData Public "DrainResult" () ((variant "Drained" (ConPos (TyCon "Bytes"))) (variant "DrainLimited" (ConPos (TyCon "Bytes")))) ())
(DImpl true "Eq" ((TyCon "DrainResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Drained" (PVar "$der$a0")) (PCon "Drained" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DrainLimited" (PVar "$der$a0")) (PCon "DrainLimited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DrainResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Drained" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DrainLimited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "park" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "park" ((PVar "extra")) (EApp (EApp (EVar "parkFor") (EApp (EVar "millis") (ELit (LInt 10)))) (EVar "extra")))
(DTypeSig false "parkFor" (TyFun (TyCon "Duration") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "parkFor" ((PVar "nap") (PVar "extra")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Deadline.after") (EVar "nap"))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "::" (EApp (EVar "Deadline.wait") (EVar "tick")) (EVar "extra"))))))
(DTypeSig false "launchNap" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "launchNap" ((PVar "looks")) (EIf (EBinOp "<" (EVar "looks") (ELit (LInt 50))) (EApp (EVar "millis") (ELit (LInt 1))) (EApp (EVar "millis") (ELit (LInt 10)))))
(DTypeSig true "read" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Bytes")))))))
(DFunDef false "read" ((PVar "p") (PVar "stream") (PVar "limit")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EApp (EVar "tryRead") (EVar "p")) (EVar "stream")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "bytes"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "bytes")))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EApp (EVar "parkRead") (EVar "p")) (EVar "stream")) (EVar "limit"))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err")))))))) (EVar "identity")))
(DTypeSig false "parkRead" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Bytes"))))))))
(DFunDef false "parkRead" ((PVar "p") (PVar "stream") (PVar "limit")) (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (EApp (EVar "outputStreamCode") (EVar "stream"))) (arm (PCon "Ok" (PVar "fd")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EListLit (EApp (EVar "waitRead") (EVar "fd"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "stream")) (EVar "limit"))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "stream")) (EVar "limit"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))))
(DTypeSig true "write" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))))))
(DFunDef false "write" ((PVar "p") (PVar "bytes")) (EApp (EApp (EApp (EVar "writeSome") (ELit (LInt 0))) (EVar "p")) (EVar "bytes")))
(DTypeSig false "writeSome" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int")))))))
(DFunDef false "writeSome" ((PVar "offset") (PVar "p") (PVar "bytes")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EIf (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (ELit (LInt 0)))) (EMatch (EApp (EApp (EApp (EApp (EVar "tryWrite") (EVar "p")) (EVar "bytes")) (EVar "offset")) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset"))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "n")))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EApp (EVar "parkWrite") (EVar "offset")) (EVar "p")) (EVar "bytes"))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))))))) (EVar "identity")))
(DTypeSig false "parkWrite" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))))))))
(DFunDef false "parkWrite" ((PVar "offset") (PVar "p") (PVar "bytes")) (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (ELit (LInt 0))) (arm (PCon "Ok" (PVar "fd")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EListLit (EApp (EVar "waitWrite") (EVar "fd"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "p")) (EVar "bytes"))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "p")) (EVar "bytes"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))))
(DTypeSig true "writeAll" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "writeAll" ((PVar "p") (PVar "bytes")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EVar "writeFrom") (ELit (LInt 0))) (EVar "p")) (EVar "bytes"))))
(DTypeSig false "writeFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "Unit")))))))
(DFunDef false "writeFrom" ((PVar "offset") (PVar "p") (PVar "bytes")) (EIf (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "p")) (EVar "bytes"))) (ELam ((PVar "wrote")) (EMatch (EVar "wrote") (arm (PCon "Ok" (PVar "n")) () (EApp (EApp (EApp (EVar "writeFrom") (EBinOp "+" (EVar "offset") (EVar "n"))) (EVar "p")) (EVar "bytes"))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (ETuple (EVar "err") (EVar "offset"))))))))))
(DTypeSig true "drain" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "DrainResult")))))))
(DFunDef false "drain" ((PVar "p") (PVar "stream") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "kept") (PVar "chunks")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "stream")) (EApp (EApp (EVar "drainChunk") (EVar "limit")) (EVar "kept")))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "Ok" (PVar "bytes")) ((GBool (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "Drained") (EApp (EVar "joined") (EVar "chunks")))))) (arm (PCon "Ok" (PVar "bytes")) () (EMatch (EVar "limit") (arm (PCon "Some" (PVar "most")) ((GBool (EBinOp ">" (EBinOp "+" (EVar "kept") (EApp (EVar "B.length") (EVar "bytes"))) (EVar "most")))) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "DrainLimited") (EApp (EApp (EVar "B.take") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EVar "most"))) (EApp (EVar "joined") (EBinOp "::" (EVar "bytes") (EVar "chunks")))))))) (arm PWild () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "kept") (EApp (EVar "B.length") (EVar "bytes")))) (EBinOp "::" (EVar "bytes") (EVar "chunks")))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyCon "Bytes")))
(DFunDef false "joined" ((PVar "chunks")) (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "chunks"))))
(DTypeSig false "drainChunk" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "drainChunk" ((PCon "None") PWild) (ELit (LInt 65536)))
(DFunDef false "drainChunk" ((PCon "Some" (PVar "most")) (PVar "kept")) (EApp (EApp (EVar "min") (ELit (LInt 65536))) (EApp (EApp (EVar "max") (ELit (LInt 1))) (EBinOp "+" (EBinOp "-" (EVar "most") (EVar "kept")) (ELit (LInt 1))))))
(DTypeSig true "wait" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "ExitStatus")))))
(DFunDef false "wait" ((PVar "p")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "status")))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EApp (EVar "exitWaits") (EVar "p")))) (ELam (PWild) (EApp (EVar "wait") (EVar "p"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err")))))))) (EVar "identity")))
(DTypeSig false "waitBounded" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyCon "List") (TyCon "Deadline")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "ExitStatus")))))))
(DFunDef false "waitBounded" ((PVar "p") (PVar "limits")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EIf (EApp (EApp (EVar "any") (EVar "Deadline.expiredNow")) (EVar "limits")) (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "None"))) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "status"))))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EVar "deferThen") (EApp (EVar "park") (EBinOp "++" (EApp (EVar "exitWaits") (EVar "p")) (EApp (EApp (EVar "map") (EVar "Deadline.wait")) (EVar "limits"))))) (ELam (PWild) (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "limits"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))))))) (EVar "identity")))
(DTypeSig false "exitWaits" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))))
(DFunDef false "exitWaits" ((PVar "p")) (EMatch (EApp (EVar "exitFd") (EVar "p")) (arm (PCon "Ok" (PVar "fd")) () (EListLit (EApp (EVar "waitRead") (EVar "fd")))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig true "start" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "program"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyCon "Process") (TyVar "program")))))))
(DFunDef false "start" ((PVar "program") (PVar "opts")) (ELetGroup ((lgb "go" (clause ((PVar "looks")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "submit") (EVar "program")) (EVar "opts")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EVar "startPoll") (EVar "ticket"))) (arm (POr (PCon "Err" (PCon "ProcessBusy")) (PCon "Err" (PCon "SubmissionQueueFull"))) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "parkFor") (EApp (EVar "launchNap") (EVar "looks"))) (EListLit))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "looks") (ELit (LInt 1))))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "err"))))))))) (EVar "identity"))))) (EApp (EApp (EVar "deferMap") (EApp (EVar "mapErr") (EApp (EVar "startErrorWith") (EApp (EApp (EVar "launchPaths") (EVar "program")) (EVar "opts"))))) (EApp (EVar "go") (ELit (LInt 0))))))
(DTypeSig false "startErrorWith" (TyFun (TyFun (TyCon "ProcessError") (TyCon "ProcessError")) (TyFun (TyApp (TyCon "StartError") (TyVar "t")) (TyApp (TyCon "StartError") (TyVar "t")))))
(DFunDef false "startErrorWith" ((PVar "f") (PCon "StartRejected" (PVar "e"))) (EApp (EVar "StartRejected") (EApp (EVar "f") (EVar "e"))))
(DFunDef false "startErrorWith" ((PVar "f") (PCon "StartCleanupPending" (PVar "e") (PVar "ticket"))) (EApp (EApp (EVar "StartCleanupPending") (EApp (EVar "f") (EVar "e"))) (EVar "ticket")))
(DTypeSig false "startPoll" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "startPoll" ((PVar "ticket")) (EApp (EApp (EVar "onCancel") (EApp (EApp (EVar "startPollFrom") (ELit (LInt 0))) (EVar "ticket"))) (EApp (EApp (EVar "abandonLaunch") (ELit (LInt 0))) (EVar "ticket"))))
(DTypeSig false "abandonLaunch" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Unit")))))
(DFunDef false "abandonLaunch" ((PVar "failed") (PVar "ticket")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (POr (PCon "Ok" (PCon "LaunchPending")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "abandonLaunch") (EVar "failed")) (EVar "ticket"))))) (arm (PCon "Err" PWild) ((GBool (EBinOp "<" (EVar "failed") (EVar "abandonFailures")))) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam (PWild) (EApp (EApp (EVar "abandonLaunch") (EBinOp "+" (EVar "failed") (ELit (LInt 1)))) (EVar "ticket"))))) (arm PWild () (EApp (EVar "deferPure") (ELit LUnit))))))) (EVar "identity")))
(DTypeSig false "abandonFailures" (TyCon "Int"))
(DFunDef false "abandonFailures" () (ELit (LInt 500)))
(DTypeSig false "startPollFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p")))))))
(DFunDef false "startPollFrom" ((PVar "looks") (PVar "ticket")) (EApp (EApp (EVar "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EVar "checkStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchStarted" (PVar "p"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EVar "p")))) (arm (POr (PCon "Ok" (PCon "LaunchPending")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "parkFor") (EApp (EVar "launchNap") (EVar "looks"))) (EListLit))) (ELam (PWild) (EApp (EApp (EVar "startPollFrom") (EBinOp "+" (EVar "looks") (ELit (LInt 1)))) (EVar "ticket"))))) (arm (PCon "Ok" (PCon "LaunchFailed" (PVar "err"))) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "err"))))) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "LaunchCancelled"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "err")) (EVar "ticket"))))))))) (EVar "identity")))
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
(DFunDef false "settleExit" ((PVar "p")) (EApp (EApp (EVar "deferThen") (EApp (EVar "Deadline.after") (EVar "killSettle"))) (ELam ((PVar "settle")) (EApp (EApp (EVar "waitBounded") (EVar "p")) (EListLit (EVar "settle"))))))
(DTypeSig false "stopStage" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "ProcessSignal") (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Deadline")) (TyFun (TyApp (TyCon "List") (TyCon "Deadline")) (TyFun (TyFun (TyCon "ExitStatus") (TyCon "StopResult")) (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))))))))))
(DFunDef false "stopStage" ((PVar "p") (PVar "sig") (PVar "mkDeadline") (PVar "limits") (PVar "done") (PVar "unfinished")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "sig"))))) (ELam ((PVar "sent")) (EMatch (EVar "sent") (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "deferThen") (EVar "mkDeadline")) (ELam ((PVar "waitOn")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "waitBounded") (EVar "p")) (EBinOp "::" (EVar "waitOn") (EVar "limits")))) (ELam ((PVar "waited")) (EMatch (EVar "waited") (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EVar "deferPure") (EApp (EVar "Ok") (EApp (EVar "done") (EVar "status"))))) (arm (PCon "Ok" (PCon "None")) () (EVar "unfinished")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "deferPure") (EApp (EVar "Err") (EVar "err"))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "Wait" false) (mem "liftIO" false) (mem "attempt" false) (mem "awaitAny" false) (mem "checkpoint" false) (mem "waitRead" false) (mem "waitWrite" false) (mem "onCancel" false) (mem "shield" false) (mem "sleep" false))))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("process") ((mem "ProcessError" true) (mem "OutputStream" false) (mem "outputStreamCode" false) (mem "ExitStatus" false) (mem "tryRead" false) (mem "tryWrite" false) (mem "streamFd" false) (mem "exitFd" false) (mem "pollExit" false) (mem "SpawnOptions" false) (mem "StartError" true) (mem "LaunchProgress" true) (mem "submit" false) (mem "checkStart" false) (mem "abortStart" false) (mem "ProcessSignal" true) (mem "signal" false) (mem "launchPaths" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "millis" false) (mem "toMillis" false))))
(DData Public "DrainResult" () ((variant "Drained" (ConPos (TyCon "Bytes"))) (variant "DrainLimited" (ConPos (TyCon "Bytes")))) ())
(DImpl true "Eq" ((TyCon "DrainResult")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Drained" (PVar "$der$a0")) (PCon "Drained" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DrainLimited" (PVar "$der$a0")) (PCon "DrainLimited" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DrainResult")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Drained" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DrainLimited" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "park" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "park" ((PVar "extra")) (EApp (EApp (EVar "parkFor") (EApp (EVar "millis") (ELit (LInt 10)))) (EVar "extra")))
(DTypeSig false "parkFor" (TyFun (TyCon "Duration") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit")))))
(DFunDef false "parkFor" ((PVar "nap") (PVar "extra")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Deadline.after") (EVar "nap"))) (ELam ((PVar "tick")) (EApp (EVar "awaitAny") (EBinOp "::" (EApp (EVar "Deadline.wait") (EVar "tick")) (EVar "extra"))))))
(DTypeSig false "launchNap" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "launchNap" ((PVar "looks")) (EIf (EBinOp "<" (EVar "looks") (ELit (LInt 50))) (EApp (EVar "millis") (ELit (LInt 1))) (EApp (EVar "millis") (ELit (LInt 10)))))
(DTypeSig true "read" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Bytes")))))))
(DFunDef false "read" ((PVar "p") (PVar "stream") (PVar "limit")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EApp (EVar "tryRead") (EVar "p")) (EVar "stream")) (EVar "limit")) (arm (PCon "Ok" (PCon "Some" (PVar "bytes"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "bytes")))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EApp (EVar "parkRead") (EVar "p")) (EVar "stream")) (EVar "limit"))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err")))))))) (EVar "identity")))
(DTypeSig false "parkRead" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Bytes"))))))))
(DFunDef false "parkRead" ((PVar "p") (PVar "stream") (PVar "limit")) (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (EApp (EVar "outputStreamCode") (EVar "stream"))) (arm (PCon "Ok" (PVar "fd")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EListLit (EApp (EVar "waitRead") (EVar "fd"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "stream")) (EVar "limit"))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "stream")) (EVar "limit"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))))
(DTypeSig true "write" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))))))
(DFunDef false "write" ((PVar "p") (PVar "bytes")) (EApp (EApp (EApp (EVar "writeSome") (ELit (LInt 0))) (EVar "p")) (EVar "bytes")))
(DTypeSig false "writeSome" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int")))))))
(DFunDef false "writeSome" ((PVar "offset") (PVar "p") (PVar "bytes")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EIf (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (ELit (LInt 0)))) (EMatch (EApp (EApp (EApp (EApp (EVar "tryWrite") (EVar "p")) (EVar "bytes")) (EVar "offset")) (EBinOp "-" (EApp (EVar "B.length") (EVar "bytes")) (EVar "offset"))) (arm (PCon "Ok" (PCon "Some" (PVar "n"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "n")))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EApp (EVar "parkWrite") (EVar "offset")) (EVar "p")) (EVar "bytes"))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))))))) (EVar "identity")))
(DTypeSig false "parkWrite" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Int"))))))))
(DFunDef false "parkWrite" ((PVar "offset") (PVar "p") (PVar "bytes")) (EMatch (EApp (EApp (EVar "streamFd") (EVar "p")) (ELit (LInt 0))) (arm (PCon "Ok" (PVar "fd")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EListLit (EApp (EVar "waitWrite") (EVar "fd"))))) (ELam (PWild) (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "p")) (EVar "bytes"))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EListLit))) (ELam (PWild) (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "p")) (EVar "bytes"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))))
(DTypeSig true "writeAll" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "Unit"))))))
(DFunDef false "writeAll" ((PVar "p") (PVar "bytes")) (EApp (EVar "checkpoint") (EApp (EApp (EApp (EVar "writeFrom") (ELit (LInt 0))) (EVar "p")) (EVar "bytes"))))
(DTypeSig false "writeFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bytes") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "ProcessError") (TyCon "Int"))) (TyCon "Unit")))))))
(DFunDef false "writeFrom" ((PVar "offset") (PVar "p") (PVar "bytes")) (EIf (EBinOp ">=" (EVar "offset") (EApp (EVar "B.length") (EVar "bytes"))) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "writeSome") (EVar "offset")) (EVar "p")) (EVar "bytes"))) (ELam ((PVar "wrote")) (EMatch (EVar "wrote") (arm (PCon "Ok" (PVar "n")) () (EApp (EApp (EApp (EVar "writeFrom") (EBinOp "+" (EVar "offset") (EVar "n"))) (EVar "p")) (EVar "bytes"))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (ETuple (EVar "err") (EVar "offset"))))))))))
(DTypeSig true "drain" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "OutputStream") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "DrainResult")))))))
(DFunDef false "drain" ((PVar "p") (PVar "stream") (PVar "limit")) (ELetGroup ((lgb "go" (clause ((PVar "kept") (PVar "chunks")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "read") (EVar "p")) (EVar "stream")) (EApp (EApp (EVar "drainChunk") (EVar "limit")) (EVar "kept")))) (ELam ((PVar "got")) (EMatch (EVar "got") (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "Ok" (PVar "bytes")) ((GBool (EBinOp "==" (EApp (EVar "B.length") (EVar "bytes")) (ELit (LInt 0))))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "Drained") (EApp (EVar "joined") (EVar "chunks")))))) (arm (PCon "Ok" (PVar "bytes")) () (EMatch (EVar "limit") (arm (PCon "Some" (PVar "most")) ((GBool (EBinOp ">" (EBinOp "+" (EVar "kept") (EApp (EVar "B.length") (EVar "bytes"))) (EVar "most")))) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "DrainLimited") (EApp (EApp (EVar "B.take") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EVar "most"))) (EApp (EVar "joined") (EBinOp "::" (EVar "bytes") (EVar "chunks")))))))) (arm PWild () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "kept") (EApp (EVar "B.length") (EVar "bytes")))) (EBinOp "::" (EVar "bytes") (EVar "chunks")))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyCon "Bytes")) (TyCon "Bytes")))
(DFunDef false "joined" ((PVar "chunks")) (EApp (EVar "B.concat") (EApp (EVar "reverse") (EVar "chunks"))))
(DTypeSig false "drainChunk" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "drainChunk" ((PCon "None") PWild) (ELit (LInt 65536)))
(DFunDef false "drainChunk" ((PCon "Some" (PVar "most")) (PVar "kept")) (EApp (EApp (EMethodRef "min") (ELit (LInt 65536))) (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EBinOp "+" (EBinOp "-" (EVar "most") (EVar "kept")) (ELit (LInt 1))))))
(DTypeSig true "wait" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "ExitStatus")))))
(DFunDef false "wait" ((PVar "p")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "status")))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EApp (EVar "exitWaits") (EVar "p")))) (ELam (PWild) (EApp (EVar "wait") (EVar "p"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err")))))))) (EVar "identity")))
(DTypeSig false "waitBounded" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyCon "List") (TyCon "Deadline")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyApp (TyCon "Option") (TyCon "ExitStatus")))))))
(DFunDef false "waitBounded" ((PVar "p") (PVar "limits")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EIf (EApp (EApp (EDictApp "any") (EVar "Deadline.expiredNow")) (EVar "limits")) (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "None"))) (EMatch (EApp (EVar "pollExit") (EVar "p")) (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "status"))))) (arm (POr (PCon "Ok" (PCon "None")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "park") (EBinOp "++" (EApp (EVar "exitWaits") (EVar "p")) (EApp (EApp (EMethodRef "map") (EVar "Deadline.wait")) (EVar "limits"))))) (ELam (PWild) (EApp (EApp (EVar "waitBounded") (EVar "p")) (EVar "limits"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))))))) (EVar "identity")))
(DTypeSig false "exitWaits" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyCon "List") (TyApp (TyCon "Wait") (TyRow ("Clock") (Some "e")))))))
(DFunDef false "exitWaits" ((PVar "p")) (EMatch (EApp (EVar "exitFd") (EVar "p")) (arm (PCon "Ok" (PVar "fd")) () (EListLit (EApp (EVar "waitRead") (EVar "fd")))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig true "start" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "SpawnOptions") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "program"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "program")))) (TyApp (TyCon "Process") (TyVar "program")))))))
(DFunDef false "start" ((PVar "program") (PVar "opts")) (ELetGroup ((lgb "go" (clause ((PVar "looks")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EApp (EVar "submit") (EVar "program")) (EVar "opts")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EVar "startPoll") (EVar "ticket"))) (arm (POr (PCon "Err" (PCon "ProcessBusy")) (PCon "Err" (PCon "SubmissionQueueFull"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "parkFor") (EApp (EVar "launchNap") (EVar "looks"))) (EListLit))) (ELam (PWild) (EApp (EVar "go") (EBinOp "+" (EVar "looks") (ELit (LInt 1))))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "err"))))))))) (EVar "identity"))))) (EApp (EApp (EMethodRef "deferMap") (EApp (EVar "mapErr") (EApp (EVar "startErrorWith") (EApp (EApp (EVar "launchPaths") (EVar "program")) (EVar "opts"))))) (EApp (EVar "go") (ELit (LInt 0))))))
(DTypeSig false "startErrorWith" (TyFun (TyFun (TyCon "ProcessError") (TyCon "ProcessError")) (TyFun (TyApp (TyCon "StartError") (TyVar "t")) (TyApp (TyCon "StartError") (TyVar "t")))))
(DFunDef false "startErrorWith" ((PVar "f") (PCon "StartRejected" (PVar "e"))) (EApp (EVar "StartRejected") (EApp (EVar "f") (EVar "e"))))
(DFunDef false "startErrorWith" ((PVar "f") (PCon "StartCleanupPending" (PVar "e") (PVar "ticket"))) (EApp (EApp (EVar "StartCleanupPending") (EApp (EVar "f") (EVar "e"))) (EVar "ticket")))
(DTypeSig false "startPoll" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DFunDef false "startPoll" ((PVar "ticket")) (EApp (EApp (EVar "onCancel") (EApp (EApp (EVar "startPollFrom") (ELit (LInt 0))) (EVar "ticket"))) (EApp (EApp (EVar "abandonLaunch") (ELit (LInt 0))) (EVar "ticket"))))
(DTypeSig false "abandonLaunch" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Unit")))))
(DFunDef false "abandonLaunch" ((PVar "failed") (PVar "ticket")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (POr (PCon "Ok" (PCon "LaunchPending")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "abandonLaunch") (EVar "failed")) (EVar "ticket"))))) (arm (PCon "Err" PWild) ((GBool (EBinOp "<" (EVar "failed") (EVar "abandonFailures")))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 10))))) (ELam (PWild) (EApp (EApp (EVar "abandonLaunch") (EBinOp "+" (EVar "failed") (ELit (LInt 1)))) (EVar "ticket"))))) (arm PWild () (EApp (EMethodRef "deferPure") (ELit LUnit))))))) (EVar "identity")))
(DTypeSig false "abandonFailures" (TyCon "Int"))
(DFunDef false "abandonFailures" () (ELit (LInt 500)))
(DTypeSig false "startPollFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyCon "Process") (TyVar "p")))))))
(DFunDef false "startPollFrom" ((PVar "looks") (PVar "ticket")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "attempt") (ELam (PWild) (EMatch (EApp (EVar "checkStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchStarted" (PVar "p"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EVar "p")))) (arm (POr (PCon "Ok" (PCon "LaunchPending")) (PCon "Err" (PCon "ProcessBusy"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "parkFor") (EApp (EVar "launchNap") (EVar "looks"))) (EListLit))) (ELam (PWild) (EApp (EApp (EVar "startPollFrom") (EBinOp "+" (EVar "looks") (ELit (LInt 1)))) (EVar "ticket"))))) (arm (PCon "Ok" (PCon "LaunchFailed" (PVar "err"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "err"))))) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "LaunchCancelled"))))) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "err")) (EVar "ticket"))))))))) (EVar "identity")))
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
(DFunDef false "settleExit" ((PVar "p")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "Deadline.after") (EVar "killSettle"))) (ELam ((PVar "settle")) (EApp (EApp (EVar "waitBounded") (EVar "p")) (EListLit (EVar "settle"))))))
(DTypeSig false "stopStage" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "ProcessSignal") (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Deadline")) (TyFun (TyApp (TyCon "List") (TyCon "Deadline")) (TyFun (TyFun (TyCon "ExitStatus") (TyCon "StopResult")) (TyFun (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult"))))))))))
(DFunDef false "stopStage" ((PVar "p") (PVar "sig") (PVar "mkDeadline") (PVar "limits") (PVar "done") (PVar "unfinished")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "sig"))))) (ELam ((PVar "sent")) (EMatch (EVar "sent") (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err")))) (arm (PCon "Ok" PWild) () (EApp (EApp (EMethodRef "deferThen") (EVar "mkDeadline")) (ELam ((PVar "waitOn")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "waitBounded") (EVar "p")) (EBinOp "::" (EVar "waitOn") (EVar "limits")))) (ELam ((PVar "waited")) (EMatch (EVar "waited") (arm (PCon "Ok" (PCon "Some" (PVar "status"))) () (EApp (EMethodRef "deferPure") (EApp (EVar "Ok") (EApp (EVar "done") (EVar "status"))))) (arm (PCon "Ok" (PCon "None")) () (EVar "unfinished")) (arm (PCon "Err" (PVar "err")) () (EApp (EMethodRef "deferPure") (EApp (EVar "Err") (EVar "err"))))))))))))))
