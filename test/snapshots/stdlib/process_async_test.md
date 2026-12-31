# META
source_lines=1130
stages=DESUGAR,MARK
# SOURCE
import async.{
  Async, run, sleep, liftIO, yield, concurrent, await, until, timeout,
  waitEvent, newEvent, setEventInPlace, awaitAny, finally
}
import async as Async
import int as Int
import list.{replicate, take}
import process.{
  SpawnOptions(..), PipeChoice(..), GroupChoice(..), ExitStatus(..),
  OutputStream(..), ProcessError(..), closeStdin, dispose, submit, abortStart,
  LaunchProgress(..), StartError(..), ProcessSignal(..), signal, rootDir,
  workDirAt, workDirPath
}
import async.cancel_token.{CancelToken}
import async.scope.{Scope, scope}
import async.deadline.{Deadline}
import process_async.{
  startUntil, waitUntil, WaitResult(..), readUntil, ReadResult(..), writeUntil,
  WriteResult(..), StartResult(..), LaunchStop(..), terminateUntil,
  StopResult(..), exitWaits, drainUntil, DrainResult(..)
}
import bytes.{encodeUtf8, decodeUtf8}
import bytes as B
import string.{repeat, startsWith, trim}
import fs.{withTempDir}
import time.instant.{Instant}
import time.duration.{millis, toMillis}
import test.{expectEqual, expectTrue, fail, labelFail}

options : SpawnOptions
options = SpawnOptions {
  arguments = [],
  workDir = rootDir,
  environment = [],
  stdin = Null,
  stdout = Null,
  stderr = Null,
  group = SameGroup,
}

pipedOptions : List String -> SpawnOptions
pipedOptions args =
  { options | arguments = args, stdin = Piped, stdout = Piped }

-- `n` steps that do nothing, none of them a place where a task is cancelled.
-- A test file is self-contained, so this is `async_cancel_test`'s helper again.
-- lint-disable-next-line rule-duplicate-body
idle : Int -> Async e Unit
idle n =
  if n <= 0 then deferPure () else deferThen (deferPure ()) (_ => idle (n - 1))

-- `operation` begun by a task that is already cancelled: the task cancels its
-- own region and takes steps enough for that to arrive, none of them a wait.
-- `None` when the operation did not complete.
-- A test file is self-contained, so this is `async_cancel_test`'s helper again.
-- lint-disable-next-line rule-duplicate-body
cancelledBefore : Async e a -> Async e (Option a)
cancelledBefore operation = defer
  stop <- liftIO (_ => newEvent ())
  until (waitEvent stop) (defer
    liftIO (_ => setEventInPlace stop)
    idle 6
    operation)

test "how a read, a write, a wait and a stop ended can be compared and printed" =
  expectEqual
    (
      True,
      [
        "ReadTimedOut",
        "WriteTimedOut 2",
        "ChildExited (Exited 3)",
        "Killed (Signalled 9 False)",
      ],
    )
    (
      ChildExited (Exited 0) == ChildExited (Exited 0)
        && Written 4 /= WriteTimedOut 4
        && ReadCancelled /= EndOfStream
        && Stopped (Exited 0) /= KillTimedOut,
      [
        debug ReadTimedOut,
        debug (WriteTimedOut 2),
        debug (ChildExited (Exited 3)),
        debug (Killed (Signalled 9 False)),
      ],
    )

test "cancel tokens retain cancellation" =
  let token = run (CancelToken.new ())
  let before = CancelToken.isCancelledNow token
  run (CancelToken.cancel token)
  expectEqual (False, True) (before, CancelToken.isCancelledNow token)

test "cancel takes priority over an expired deadline" =
  let deadline = run (Deadline.after (millis -1))
  let token = run (CancelToken.new ())
  run (CancelToken.cancel token)
  let result = run (startUntil "/bin/true" options deadline token)
  expectTrue (match result
    Ok (StartCancelled LaunchStopped) => True
    _ => False)

test "expired deadline stops before submission" =
  let deadline = run (Deadline.after (millis -1))
  let result = run (startUntil "/bin/true" options deadline CancelToken.never)
  expectTrue (match result
    Ok (StartTimedOut LaunchStopped) => True
    _ => False)

test "deadline wait remains absolute after delayed scheduling" =
  let deadline = run (Deadline.after (millis 5))
  run (sleep (millis 20))
  expectTrue (Deadline.expiredNow deadline)

test "launch transfers an owner and observes direct child exit" =
  let deadline = run (Deadline.after (millis 5000))
  let outcome = run (startUntil "/bin/true" options deadline CancelToken.never)
  let result = match outcome
    Ok (Started p) =>
      let exited = run (waitUntil p deadline CancelToken.never)
      let disposed = dispose p
      match (exited, disposed)
        (Ok (ChildExited (Exited 0)), Ok _) => True
        _ => False
    _ => False
  expectTrue result

-- Starts `/bin/true` and waits for it: whether it ran and exited with 0.
startAndWait : Deadline -> Async <Clock, Exec "/bin/true" | e> Bool
startAndWait deadline = deferThen
  (startUntil "/bin/true" options deadline CancelToken.never)
  (outcome => match outcome
    Ok (Started p) => deferThen
      (waitUntil p deadline CancelToken.never)
      (exited => liftIO (_ => match (exited, dispose p)
        (Ok (ChildExited (Exited 0)), Ok _) => True
        _ => False))
    _ => deferPure False)

test "more tasks than the launch queue holds all start their program" =
  let deadline = run (Deadline.after (millis 20000))
  let ran = run (concurrent (replicate 24 (startAndWait deadline)))
  expectEqual 24 (count identity ran)

test "a wait watches the child's exit while it runs, and nothing of a collected child" =
  let deadline = run (Deadline.after (millis 5000))
  let outcome =
    run
      (startUntil
        "/bin/sh"
        (pipedOptions ["-c", "read line"])
        deadline
        CancelToken.never)
  let result = match outcome
    Ok (Started p) =>
      let running = length (exitWaits p)
      let closed = closeStdin p
      let exited = run (waitUntil p deadline CancelToken.never)
      let collected = length (exitWaits p)
      let disposed = dispose p
      match (running, closed, exited, collected, disposed)
        (1, Ok _, Ok (ChildExited (Exited _)), 0, Ok _) => True
        _ => False
    _ => False
  expectTrue result

test "writes and reads child pipes with exact bytes" =
  let opts = pipedOptions []
  let deadline = run (Deadline.after (millis 5000))
  let started = run (startUntil "/bin/cat" opts deadline CancelToken.never)
  let result = match started
    Ok (Started p) =>
      let empty = run (writeUntil p (encodeUtf8 "") deadline CancelToken.never)
      let written =
        run (writeUntil p (encodeUtf8 "hello") deadline CancelToken.never)
      let closed = closeStdin p
      let read = run (readUntil p ChildStdout 100 deadline CancelToken.never)
      let exited = run (waitUntil p deadline CancelToken.never)
      let disposed = dispose p
      match (empty, written, closed, read, exited, disposed)
        (Ok (Written 0), Ok (Written 5), Ok _, Ok (Read bytes), Ok (ChildExited (Exited 0)), Ok _) =>
          decodeUtf8 bytes == Some "hello"
        _ => False
    _ => False
  expectTrue result

test "cancellation wakes a parked read" =
  let opts = pipedOptions []
  let deadline = run (Deadline.after (millis 5000))
  let started = run (startUntil "/bin/cat" opts deadline CancelToken.never)
  let result = match started
    Ok (Started p) =>
      let token = run (CancelToken.new ())
      let reading = scope
        (owner => deferThen
          (Scope.spawn
            owner
            (deferThen (sleep (millis 20)) (_ => CancelToken.cancel token)))
          (_ => readUntil p ChildStdout 100 deadline token))
      let read = run reading
      let closed = closeStdin p
      let exited = run (waitUntil p deadline CancelToken.never)
      let disposed = dispose p
      match (read, closed, exited, disposed)
        (Ok ReadCancelled, Ok _, Ok (ChildExited (Exited 0)), Ok _) => True
        _ => False
    _ => False
  expectTrue result

test "backpressured write returns its committed prefix on timeout" =
  let opts = pipedOptions ["-c", "sleep 0.3; wc -c"]
  let launchDeadline = run (Deadline.after (millis 5000))
  let started = run (startUntil "/bin/sh" opts launchDeadline CancelToken.never)
  let result = match started
    Ok (Started p) =>
      let bytes = encodeUtf8 (repeat 1000000 "x")
      let deadline = run (Deadline.after (millis 100))
      let written = run (writeUntil p bytes deadline CancelToken.never)
      let closed = closeStdin p
      let observed =
        run (readUntil p ChildStdout 100 launchDeadline CancelToken.never)
      let exited = run (waitUntil p launchDeadline CancelToken.never)
      let disposed = dispose p
      match (written, closed, observed, exited, disposed)
        (Ok (WriteTimedOut n), Ok _, Ok (Read count), Ok (ChildExited (Exited 0)), Ok _) =>
          n > 0
            && n < 1000000
            && map trim (decodeUtf8 count) == Some (intToString n)
        _ => False
    _ => False
  expectTrue result

test "backpressured cancellation retains its committed prefix" =
  let opts = pipedOptions ["-c", "sleep 0.3; wc -c"]
  let deadline = run (Deadline.after (millis 5000))
  let started = run (startUntil "/bin/sh" opts deadline CancelToken.never)
  let result = match started
    Ok (Started p) =>
      let token = run (CancelToken.new ())
      let bytes = encodeUtf8 (repeat 1000000 "x")
      let writing = scope
        (owner => deferThen
          (Scope.spawn
            owner
            (deferThen (sleep (millis 100)) (_ => CancelToken.cancel token)))
          (_ => writeUntil p bytes deadline token))
      let written = run writing
      let closed = closeStdin p
      let observed =
        run (readUntil p ChildStdout 100 deadline CancelToken.never)
      let exited = run (waitUntil p deadline CancelToken.never)
      let disposed = dispose p
      match (written, closed, observed, exited, disposed)
        (Ok (WriteCancelled n), Ok _, Ok (Read count), Ok (ChildExited (Exited 0)), Ok _) =>
          n > 0
            && n < 1000000
            && map trim (decodeUtf8 count) == Some (intToString n)
        _ => False
    _ => False
  expectTrue result

yieldSteps : Int -> Async e Unit
yieldSteps n =
  if n <= 0 then deferPure () else deferThen yield (_ => yieldSteps (n - 1))

test "continuous writable progress yields to cancellation" =
  let opts = SpawnOptions {
    arguments = ["-c", "cat >/dev/null"],
    workDir = rootDir,
    environment = [],
    stdin = Piped,
    stdout = Null,
    stderr = Null,
    group = SameGroup,
  }
  let deadline = run (Deadline.after (millis 5000))
  let started = run (startUntil "/bin/sh" opts deadline CancelToken.never)
  let result = match started
    Ok (Started p) =>
      let token = run (CancelToken.new ())
      let bytes = encodeUtf8 (repeat 10000000 "x")
      let cancelTask = deferThen (yieldSteps 30) (_ => CancelToken.cancel token)
      let writing = scope
        (owner => deferThen (Scope.spawn owner cancelTask) (_ =>
          writeUntil p bytes deadline token))
      let written = run writing
      let closed = closeStdin p
      let exited = run (waitUntil p deadline CancelToken.never)
      let disposed = dispose p
      match (written, closed, exited, disposed)
        (Ok (WriteCancelled n), Ok _, Ok (ChildExited (Exited 0)), Ok _) =>
          n > 0 && n < 10000000
        _ => False
    _ => False
  expectTrue result

drainLaunch : LaunchTicket p -> Int -> <Clock, Exec p> Bool
drainLaunch _ 0 = False
drainLaunch ticket n = match abortStart ticket
  Ok LaunchAborted => True
  Ok (LaunchFailed _) => True
  Ok LaunchPending =>
    sleepMs 5
    drainLaunch ticket (n - 1)
  Err ProcessBusy =>
    sleepMs 5
    drainLaunch ticket (n - 1)
  _ => False

cleanupStart : Result (StartError (LaunchTicket p)) (StartResult (Process p) (LaunchTicket p)) ->
  Deadline ->
  <Clock, Exec p | e> Bool
cleanupStart (Ok (Started p)) deadline =
  let closed = closeStdin p
  let exited = run (waitUntil p deadline CancelToken.never)
  let disposed = dispose p
  match (closed, exited, disposed)
    (Ok _, Ok (ChildExited _), Ok _) => True
    _ => False
cleanupStart (Ok (StartTimedOut (LaunchCleanupPending ticket _))) _ =
  drainLaunch ticket 400
cleanupStart (Ok (StartCancelled (LaunchCleanupPending ticket _))) _ =
  drainLaunch ticket 400
cleanupStart (Err (StartCleanupPending _ ticket)) _ = drainLaunch ticket 400
cleanupStart (Ok (StartTimedOut LaunchStopped)) _ = True
cleanupStart (Ok (StartCancelled LaunchStopped)) _ = True
cleanupStart (Err (StartRejected _)) _ = True
cleanupStart _ _ = False

test "partial launch outcomes release their owners" =
  let deadline = run (Deadline.after (millis 5000))
  let started = run (startUntil "/bin/true" options deadline CancelToken.never)
  let cleanedStarted = cleanupStart started deadline
  let timed = match submit "/bin/true" options
    Ok ticket =>
      cleanupStart
        (Ok (StartTimedOut (LaunchCleanupPending ticket None)))
        deadline
    Err _ => False
  let cancelled = match submit "/bin/true" options
    Ok ticket =>
      cleanupStart
        (Ok (StartCancelled (LaunchCleanupPending ticket None)))
        deadline
    Err _ => False
  let rejected = match submit "/bin/true" options
    Ok ticket =>
      cleanupStart (Err (StartCleanupPending ProcessBusy ticket)) deadline
    Err _ => False
  let stopped = cleanupStart (Ok (StartTimedOut LaunchStopped)) deadline
  let refused = cleanupStart (Err (StartRejected ProcessBusy)) deadline
  expectEqual
    [True, True, True, True, True, True]
    [cleanedStarted, timed, cancelled, rejected, stopped, refused]

test "a backpressured worker does not prevent another worker or status progress" =
  let stalled = pipedOptions ["-c", "sleep 0.3; wc -c"]
  let echo = pipedOptions []
  let deadline = run (Deadline.after (millis 5000))
  let first = run (startUntil "/bin/sh" stalled deadline CancelToken.never)
  let second = run (startUntil "/bin/cat" echo deadline CancelToken.never)
  let result = match (first, second)
    (Ok (Started a), Ok (Started b)) =>
      let token = run (CancelToken.new ())
      let progress = Ref False
      let status = Ref False
      let offset = Ref 0
      let writing = deferThen
        (writeUntil a (encodeUtf8 (repeat 1000000 "x")) deadline token)
        (outcome => liftIO (_ => match outcome
          Ok (WriteCancelled n) => offset := n
          _ => ()))
      let concurrent = scope
        (owner => deferThen
          (Scope.spawn owner writing)
          (_ => deferThen
            (Scope.spawn
              owner
              (deferThen (sleep (millis 20)) (_ => liftIO (_ =>
                status := True))))
            (_ => deferThen
              (writeUntil b (encodeUtf8 "ready") deadline CancelToken.never)
              (sent => deferThen
                (readUntil b ChildStdout 100 deadline CancelToken.never)
                (received => deferThen
                  (sleep (millis 100))
                  (_ => deferThen
                    (liftIO (_ =>
                      progress :=
                        !status
                          && (match (sent, received)
                            (Ok (Written 5), Ok (Read bytes)) =>
                              decodeUtf8 bytes == Some "ready"
                            _ => False)))
                    (_ => CancelToken.cancel token)))))))
      run concurrent
      let closedA = closeStdin a
      let closedB = closeStdin b
      let observed =
        run (readUntil a ChildStdout 100 deadline CancelToken.never)
      let exitedA = run (waitUntil a deadline CancelToken.never)
      let exitedB = run (waitUntil b deadline CancelToken.never)
      let disposedA = dispose a
      let disposedB = dispose b
      match (observed, exitedA, exitedB, disposedA, disposedB, closedA, closedB)
        (Ok (Read count), Ok (ChildExited (Exited 0)), Ok (ChildExited (Exited 0)), Ok _, Ok _, Ok _, Ok _) =>
          !progress
            && !status
            && !offset > 0
            && !offset < 1000000
            && map trim (decodeUtf8 count) == Some (intToString !offset)
        _ => False
    _ =>
      let cleanupDeadline = run (Deadline.after (millis 5000))
      let _ = cleanupStart first cleanupDeadline
      let _ = cleanupStart second cleanupDeadline
      False
  expectTrue result

sleeper : SpawnOptions
sleeper = { options | arguments = ["30"] }

-- The bound, in milliseconds, that every start and every cleanup wait ends at.
boundMs : Int
boundMs = 5000

deadlineIn : Int -> <Clock | e> Deadline
deadlineIn ms = run (Deadline.after (millis ms))

-- A child the stop left running (`KillTimedOut`, or a stop that errored) is
-- sent `Kill` and waited for under `boundMs`, so a failing test leaks no
-- process. A child the stop already ended is left alone.
reapAfterStop : Process p ->
  Result ProcessError StopResult ->
  <Clock, Exec p> Unit
reapAfterStop _ (Ok (Stopped _)) = ()
reapAfterStop _ (Ok (Killed _)) = ()
reapAfterStop p _ =
  bestEffort "the child may already be gone" (signal p Kill)
  bestEffort
    "the wait only reaps; dispose reports whether the child ended"
    (run (waitUntil p (deadlineIn boundMs) CancelToken.never))

-- The stop's answer, the milliseconds the stop took, and the dispose's answer,
-- each reported apart. Only the stop is timed.
stopAndDispose : Process p ->
  Int ->
  Deadline ->
  <Clock, Exec p | e> (Result ProcessError StopResult, Int, Result ProcessError Unit)
stopAndDispose p graceMs deadline =
  let t0 = Instant.now ()
  let stopped = run (terminateUntil p (millis graceMs) deadline)
  let ms = toMillis (Instant.elapsed t0)
  reapAfterStop p stopped
  (stopped, ms, dispose p)

stopSleeper : Int -> <Clock, Exec "/bin/sleep"> Option StopResult
stopSleeper graceMs =
  let deadline = deadlineIn boundMs
  match run (startUntil "/bin/sleep" sleeper deadline CancelToken.never)
    Ok (Started p) => match stopAndDispose p graceMs deadline
      (Ok result, _, Ok _) => Some result
      _ => None
    _ => None

test "terminate on a disposed handle is ProcessClosed" =
  let deadline = run (Deadline.after (millis 5000))
  match run (startUntil "/bin/true" options deadline CancelToken.never)
    Ok (Started p) =>
      let exited = run (waitUntil p deadline CancelToken.never)
      let disposed = dispose p
      let stopped = run (terminateUntil p (millis 100) deadline)
      expectTrue (match (exited, disposed, stopped)
        (Ok (ChildExited _), Ok _, Err ProcessClosed) => True
        _ => False)
    _ => expectTrue False

test "a child that honours Terminate within grace is Stopped" = expectTrue
  (match stopSleeper 2000
    Some (Stopped (Signalled _ _)) => True
    _ => False)

test "zero grace goes straight to Kill" = expectTrue (match stopSleeper 0
  Some (Killed _) => True
  _ => False)

stubborn : SpawnOptions
stubborn = { options |
  arguments = ["-c", "trap '' TERM; echo ready; exec sleep 30"],
  stdout = Piped,
  group = OwnGroup,
}

-- The child reports readiness once its TERM trap is installed, so a Terminate
-- sent after the read cannot land before the trap. A child that never reports
-- ends the start at its `boundMs` deadline, is killed, and gives an `Err`.
-- A stop that ends in `KillTimedOut` is still an `Ok`, so the row can name it.
stopStubborn : (Int, Int) ->
  <Clock, Exec "/bin/sh"> Result String (StopResult, Int)
stopStubborn (deadlineMs, graceMs) =
  let start = deadlineIn boundMs
  match run (startUntil "/bin/sh" stubborn start CancelToken.never)
    Ok (Started p) =>
      match run (readUntil p ChildStdout 100 start CancelToken.never)
        Ok (Read _) => match stopAndDispose p graceMs (deadlineIn deadlineMs)
          (Ok KillTimedOut, ms, _) => Ok (KillTimedOut, ms)
          (Ok result, ms, Ok _) => Ok (result, ms)
          (Ok result, ms, Err _) =>
            Err
              "\{showResult result} after \{intToString ms} ms, then dispose failed"
          (Err _, _, _) => Err "the stop answered an error"
        _ =>
          match stopAndDispose p 0 (deadlineIn boundMs)
            (_, _, disposed) =>
              bestEffort "the child is being abandoned" disposed
          Err "the child never reported ready within \{intToString boundMs} ms"
    _ => Err "the child did not start"

showStatus : ExitStatus -> String
showStatus (Exited code) = "Exited \{intToString code}"
showStatus (Signalled sig core) = "Signalled \{intToString sig} \{debug core}"

showResult : StopResult -> String
showResult (Stopped status) = "Stopped \{showStatus status}"
showResult (Killed status) = "Killed \{showStatus status}"
showResult KillTimedOut = "KillTimedOut"

test "the Terminate grace wait ends at the caller deadline" =
  let grace = 10000
  match stopStubborn (1000, grace)
    Ok (result, ms) =>
      labelFail
        "\{showResult result} after \{intToString ms} ms"
        (expectTrue (match result
          Killed _ => ms < grace
          _ => False))
    Err why => fail why

test "an expired deadline still observes the child reaped by Kill" =
  match stopStubborn (-1, 0)
    Ok (result, ms) =>
      labelFail
        "\{showResult result} after \{intToString ms} ms"
        (expectTrue (match result
          Killed _ => True
          _ => False))
    Err why => fail why

-- What `drainUntil` answers for the standard output of `sh -c script`, read
-- with `limit` and a deadline `ms` from now while `prepare` runs beside it;
-- the child is then killed.
drainShell : String ->
  Option Int ->
  Int ->
  (CancelToken -> Async <Clock, Exec "/bin/sh"> Unit) ->
  <Clock, Exec "/bin/sh"> Result String DrainResult
drainShell script limit ms prepare =
  let opts = { options | arguments = ["-c", script], stdout = Piped }
  let deadline = run (Deadline.after (millis ms))
  match run (startUntil "/bin/sh" opts deadline CancelToken.never)
    Ok (Started p) =>
      let drained =
        run
          (scope
            (owner => deferThen
              (CancelToken.new ())
              (token => deferThen (Scope.spawn owner (prepare token)) (_ =>
                drainUntil p ChildStdout limit deadline token))))
      let later = run (Deadline.after (millis 2000))
      bestEffort
        "the child is killed only to clean up"
        (run (terminateUntil p (millis 0) later))
      bestEffort "the child is already collected" (dispose p)
      mapErr debug drained
    _ => Err "the child did not start"

-- Launches a shell that writes a file of its own after 300 ms, in a region
-- that is cancelled after `turns` turns of the scheduler.  The cancellation
-- finds the launch not yet asked for, in flight, or over with the child
-- started, as `turns` and the speed of the launch have it.  A child that
-- started is its owner's to stop, and is stopped here.
cancelledLaunch : String -> Int -> <Clock, Exec> Result String String
cancelledLaunch dir turns =
  let stop = newEvent ()
  let deadline = run (Deadline.after (millis 5000))
  let opts = { options |
    arguments = ["-c", "sleep 0.3; : > \"$1\"", "sh", markerOf dir turns],
  }
  let outcome =
    run
      (scope
        (owner => deferThen
          (Scope.spawn
            owner
            (deferThen (yieldSteps turns) (_ => liftIO (_ =>
              setEventInPlace stop))))
          (_ =>
            until
              (waitEvent stop)
              (startUntil "/bin/sh" opts deadline CancelToken.never))))
  match outcome
    None => Ok "cancelled"
    Some (Ok (Started p)) => match (
      run (terminateUntil p (millis 0) deadline),
      dispose p,
    )
      (Ok (Killed _), Ok _) => Ok "started, and stopped by its owner"
      (stopped, disposed) =>
        Err "started, then \{debug stopped} and \{debug disposed}"
    Some (Ok _) => Err "stopped by its deadline or token"
    Some (Err e) => Err "failed: \{display e}"

markerOf : String -> Int -> String
markerOf dir turns = "\{dir}/ran-\{intToString turns}"

-- Which launches ended in a way they should not have, and which children ran
-- on to write their marker.  Neither should hold any.
launchesCutAt : List Int ->
  String ->
  <Clock, Exec, FileRead> (List (Result String String), List String)
launchesCutAt cuts dir =
  let ended = map (cancelledLaunch dir) cuts
  run (sleep (millis 700))
  (filter isErr ended, filter fileExists (map (markerOf dir) cuts))

test "a launch whose task is cancelled leaves no child running, whenever the cancellation arrives" =
  expectEqual
    (Ok ([], []))
    (withTempDir "medaka-process-async-cancel" (launchesCutAt [0..=7]))

-- Stops a child that ignores Terminate, with 300 ms of grace, from a task
-- that is cancelled 50 ms in: the stop is in its grace then, with the kill
-- still to come.
stopWhileCancelled : Unit -> <Clock, Exec "/bin/sh"> Result String String
stopWhileCancelled _ =
  let start = deadlineIn boundMs
  match run (startUntil "/bin/sh" stubborn start CancelToken.never)
    Ok (Started p) =>
      let ready = run (readUntil p ChildStdout 100 start CancelToken.never)
      let stopped =
        run
          (timeout
            (millis 50)
            (terminateUntil p (millis 300) (deadlineIn boundMs)))
      reapAfterStop p (optionOr (Ok KillTimedOut) stopped)
      bestEffort "the child is already collected" (dispose p)
      match (ready, stopped)
        (Ok (Read _), Some (Ok (Killed _))) => Ok "killed"
        (Ok (Read _), None) =>
          Err "the stop was cancelled, and the child left running"
        (Ok (Read _), Some other) => Err "the stop answered \{debug other}"
        _ => Err "the child never reported ready"
    _ => Err "the child did not start"

test "a stop goes on to the kill though the task that asked for it is cancelled meanwhile" =
  expectEqual (Ok "killed") (stopWhileCancelled ())

-- The directory is removed after `workDirAt` accepts it, so the launch is what
-- finds it missing.
test "a launch into a missing directory names it" =
  let deadline = run (Deadline.after (millis 5000))
  match withTempDir "medaka-process-async-gone" (dir => workDirAt dir)
    Ok (Ok gone) =>
      let opts = { options | workDir = gone }
      expectEqual
        "could not start the program: entering its working directory failed: \{workDirPath gone}: no such file or directory"
        (match run (startUntil "/bin/true" opts deadline CancelToken.never)
          Err e => display e
          Ok _ => "the launch did not fail")
    other => fail "no removed directory: \{debug other}"

test "a launch carries many arguments, many variables and a long argument" =
  let deadline = run (Deadline.after (millis 5000))
  let script = "[ $# -eq 301 ] && [ ${#1} -eq 100000 ] && [ \"$V299\" = y ]"
  let opts = { options |
    arguments = ["-c", script, "sh", repeat 100000 "x"] ++ replicate 300 "a",
    environment = map (i => ("V\{intToString i}", "y")) [0..300],
  }
  let result = match run (startUntil "/bin/sh" opts deadline CancelToken.never)
    Ok (Started p) =>
      let exited = run (waitUntil p deadline CancelToken.never)
      match dispose p
        Ok _ => debug exited
        Err e => "dispose failed: \{debug e}"
    Ok _ => "the launch ended without a child"
    Err e => debug e
  expectEqual
    (debug (Ok (ChildExited (Exited 0)) : Result ProcessError WaitResult))
    result

drainedText : Result String DrainResult -> Result String String
drainedText r = match r
  Ok (Drained b) => Ok "Drained \{text b}"
  Ok (DrainLimited b) => Ok "DrainLimited \{text b}"
  Ok (DrainTimedOut b) => Ok "DrainTimedOut \{text b}"
  Ok (DrainCancelled b) => Ok "DrainCancelled \{text b}"
  Err e => Err e
  where
    text b = option "?" identity (decodeUtf8 b)

test "a drain reads a stream to its end" =
  expectEqual
    (Ok "Drained hello world")
    (drainedText
      (drainShell "printf hello; printf ' world'" None 5000 (_ =>
        deferPure ())))

test "a drain keeps exactly the limit, and says so only when the child wrote more" =
  expectEqual
    [
      Ok "Drained hello",
      Ok "DrainLimited hello",
      Ok "DrainLimited ",
      Ok "Drained ",
    ]
    [
      drainedText (drainShell "printf hello" (Some 5) 5000 (_ => deferPure ())),
      drainedText
        (drainShell "printf hello; printf ' world'" (Some 5) 5000 (_ =>
          deferPure ())),
      drainedText (drainShell "printf hello" (Some 0) 5000 (_ => deferPure ())),
      drainedText (drainShell "true" (Some 0) 5000 (_ => deferPure ())),
    ]

test "a drain of more than one read's worth answers every byte" = expectEqual
  (Ok 200005)
  (match drainShell "head -c 200005 /dev/zero" None 5000 (_ => deferPure ())
    Ok (Drained b) => Ok (B.length b)
    other => Err (debug other))

test "a drain stopped by its deadline or its token answers what it had read" =
  expectEqual
    [Ok "DrainTimedOut ab", Ok "DrainCancelled ab"]
    [
      drainedText
        (drainShell "printf ab; exec sleep 5" None 300 (_ => deferPure ())),
      drainedText
        (drainShell
          "printf ab; exec sleep 5"
          None
          5000
          (token =>
            deferThen (sleep (millis 200)) (_ => CancelToken.cancel token))),
    ]

-- The pattern `drainUntil`'s documentation gives: each stream drained in a
-- task of its own while the child is waited for.  The child writes more than
-- a pipe holds to both, so it finishes only if both are read at once.
test "draining both streams in tasks of their own collects a child that fills both" =
  let opts = { options |
    arguments =
      ["-c", "head -c 200000 /dev/zero; head -c 150000 /dev/zero >&2"],
    stdout = Piped,
    stderr = Piped,
  }
  let deadline = run (Deadline.after (millis 10000))
  let token = CancelToken.never
  let collected = match run (startUntil "/bin/sh" opts deadline token)
    Ok (Started p) =>
      let run = scope
        (owner => deferThen
          (Scope.spawnTask owner (drainUntil p ChildStdout None deadline token))
          (outTask => deferThen
            (Scope.spawnTask
              owner
              (drainUntil p ChildStderr None deadline token))
            (errTask => deferThen
              (waitUntil p deadline token)
              (ended => deferThen
                (await outTask)
                (out => deferThen (await errTask) (err => deferPure (
                  ended,
                  out,
                  err,
                )))))))
      let answer = Async.run run
      bestEffort "the child is already collected" (dispose p)
      match answer
        (Ok (ChildExited (Exited 0)), Ok (Drained out), Ok (Drained err)) =>
          Ok (B.length out, B.length err)
        other => Err (debug other)
    _ => Err "the child did not start"
  expectEqual (Ok (200000, 150000)) collected

test "a read begun by a cancelled task takes nothing of the output already waiting" =
  let deadline = run (Deadline.after (millis 5000))
  let opts = pipedOptions ["-c", "printf waiting"]
  match run (startUntil "/bin/sh" opts deadline CancelToken.never)
    Ok (Started p) =>
      -- once the child has exited, what it wrote is in the pipe
      let exited = run (waitUntil p deadline CancelToken.never)
      let cut =
        run
          (cancelledBefore
            (readUntil p ChildStdout 100 deadline CancelToken.never))
      let kept = run (readUntil p ChildStdout 100 deadline CancelToken.never)
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        (
          "Ok (ChildExited (Exited 0))",
          None,
          debug
            (Ok (Read (encodeUtf8 "waiting")) : Result ProcessError ReadResult),
        )
        (debug exited, map debug cut, debug kept)
    _ => fail "the child did not start"

test "a write begun by a cancelled task sends nothing though the pipe has room" =
  let deadline = run (Deadline.after (millis 5000))
  let started =
    run (startUntil "/bin/cat" (pipedOptions []) deadline CancelToken.never)
  match started
    Ok (Started p) =>
      let cut =
        run
          (cancelledBefore
            (writeUntil p (encodeUtf8 "lost") deadline CancelToken.never))
      let cutEmpty =
        run
          (cancelledBefore
            (writeUntil p (encodeUtf8 "") deadline CancelToken.never))
      let sent =
        run (writeUntil p (encodeUtf8 "kept") deadline CancelToken.never)
      let closed = closeStdin p
      let echoed =
        run (drainUntil p ChildStdout None deadline CancelToken.never)
      let exited = run (waitUntil p deadline CancelToken.never)
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        (
          (None, None),
          "Ok (Written 4)",
          "Ok ()",
          Ok "Drained kept",
          "Ok (ChildExited (Exited 0))",
        )
        (
          (map debug cut, map debug cutEmpty),
          debug sent,
          debug closed,
          drainedText (mapErr debug echoed),
          debug exited,
        )
    _ => fail "the child did not start"

-- A write of its own tag to the child, begun `wait` steps into a region that
-- is cut after `cut` steps: the tag when the region answered that the write
-- finished.
cutWrite : Scope ->
  Process p ->
  Deadline ->
  (Int, Int) ->
  Async <Clock, Exec p | e> (Option String)
cutWrite owner p deadline (cut, wait) = defer
  let tag = "[\{debug cut}.\{debug wait}]"
  stop <- liftIO (_ => newEvent ())
  Scope.spawn
    owner
    (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
  answer <- until
    (waitEvent stop)
    (deferThen (idle wait) (_ =>
      writeUntil p (encodeUtf8 tag) deadline CancelToken.never))
  deferPure (match answer
    Some (Ok (Written _)) => Some tag
    _ => None)

-- The answers of `cutWrite` at each of `turns`, the last first.
cutWrites : Scope ->
  Process p ->
  Deadline ->
  List (Int, Int) ->
  Async <Clock, Exec p | e> (List (Option String))
cutWrites owner p deadline turns = go turns []
  where
    go [] seen = deferPure seen
    go (at :: rest) seen =
      deferThen (cutWrite owner p deadline at) (tag => go rest (tag :: seen))

-- Every cut and start up to 12 steps.  Each tag fits the pipe at once, so a
-- write has put its whole tag in the pipe or nothing.  What the child echoes
-- is compared with the tags of the writes that answered: a write that was
-- cut and still wrote, or one that wrote and was then cut, is a difference.
test "a pipe write cut at any turn has reached the child exactly when it answered that it finished" =
  let deadline = run (Deadline.after (millis 5000))
  let started =
    run (startUntil "/bin/cat" (pipedOptions []) deadline CancelToken.never)
  match started
    Ok (Started p) =>
      let turns = flatMap (cut => map (wait => (cut, wait)) [0..=12]) [0..=12]
      let seen = run (scope (owner => cutWrites owner p deadline turns))
      let closed = closeStdin p
      let echoed =
        run (drainUntil p ChildStdout None deadline CancelToken.never)
      let exited = run (waitUntil p deadline CancelToken.never)
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        (
          Ok ("Drained " ++ fold (acc tag => optionOr "" tag ++ acc) "" seen),
          True,
          True,
          "Ok ()",
          "Ok (ChildExited (Exited 0))",
        )
        (
          drainedText (mapErr debug echoed),
          any isSome seen,
          any isNone seen,
          debug closed,
          debug exited,
        )
    _ => fail "the child did not start"

-- Busy until `ms` milliseconds after `t0`.
holdSince : Instant -> Int -> <Clock> Unit
holdSince t0 ms = go ()
  where
    go _ = if toMillis (Instant.elapsed t0) >= ms then () else go ()

-- Three milliseconds of the scheduler's time, then whether `done` is set.
held : Ref Bool -> <Clock> Bool
held done =
  holdSince (Instant.now ()) 3
  !done

-- Holds the scheduler for three milliseconds in every second round until
-- `done` is set.  Its loop is two steps, a call and a bind, as the loop of a
-- write is, so a hold falls between any two looks of a writer, which is time
-- for a child to empty the pipe.  It never waits, so it ends by itself after
-- 200 rounds: under a scheduler that ran a task until it waits, nothing
-- else would ever set `done`.
pacer : Ref Bool -> Async <Clock | e> Unit
pacer done = go 200
  where
    go =
      (left => deferThen (liftIO (_ => held done)) (over =>
        if over || left <= 0 then
          deferPure ()
        else
          go (left - 1))) : Int -> Async <Clock | e> Unit

-- Yields in turn `rounds` times: a task that is running, and ends at the
-- yield its cancellation finds it in.  The count is far past the cut of any
-- region here, and is a count at all because of the control that runs this
-- file under a scheduler that never changes task at a yield, where a loop
-- without one would not end.
spinning : Int -> Async e Unit
spinning rounds =
  if rounds <= 0 then
    deferPure ()
  else
    deferThen yield (_ => spinning (rounds - 1))

-- A write of `message` under a token that nothing cancels but a finalizer of
-- the cancellation that ends the writing task.  The region is cut after `cut`
-- steps, the write begins `wait` steps in, and the task whose finalizer
-- cancels the token starts `start` steps in: over the three, the finalizer
-- falls in every turn there is between two looks of the write.  The answer
-- the writing task got, when it got one.
tokenWrite : Scope ->
  Process p ->
  String ->
  (Int, Int, Int) ->
  Async <Clock, Exec p | e> (Option String)
tokenWrite owner p message (cut, wait, start) = defer
  got <- liftIO (_ => Ref None)
  stop <- liftIO (_ => newEvent ())
  token <- CancelToken.new ()
  Scope.spawn
    owner
    (deferThen (idle cut) (_ => liftIO (_ => setEventInPlace stop)))
  _ <- until
    (waitEvent stop)
    (scope (inner => defer
      Scope.spawn
        inner
        (deferThen (idle start) (_ =>
          finally (spinning 400) (CancelToken.cancel token)))
      idle wait
      answer <- writeUntil p (encodeUtf8 message) Deadline.never token
      liftIO (_ => got := Some (debug answer))))
  liftIO (_ => !got)

-- `tokenWrite` at each of `turns`: each with the message it wrote, the last
-- first.  A message is the turn's own tag, or empty when `tagged` is not set.
tokenWrites : Scope ->
  Process p ->
  Bool ->
  List (Int, Int, Int) ->
  Async <Clock, Exec p | e> (List (String, Option String))
tokenWrites owner p tagged turns = go turns []
  where
    go [] seen = deferPure seen
    go (at :: rest) seen =
      let message = if tagged then debug at else ""
      deferThen (tokenWrite owner p message at) (answer =>
        go rest ((message, answer) :: seen))

-- A write under a token is told that the token was cancelled only by a task
-- that goes on.  Here nothing cancels the token but the cancellation of the
-- writing task itself, so every answer is that the whole message went out,
-- and what the child echoes is the messages of the writes that answered.
test "a pipe write cancelled with the task that cancels its token does not answer that it was cancelled" =
  let deadline = run (Deadline.after (millis 5000))
  let started =
    run (startUntil "/bin/cat" (pipedOptions []) deadline CancelToken.never)
  match started
    Ok (Started p) =>
      let turns =
        flatMap
          (cut =>
            flatMap
              (wait => map (start => (cut, wait, start)) [0..=5])
              [0..=10])
          [0..=20]
      let seen = run (scope (owner => tokenWrites owner p True turns))
      let empty = run (scope (owner => tokenWrites owner p False turns))
      let closed = closeStdin p
      let echoed =
        run (drainUntil p ChildStdout None deadline CancelToken.never)
      let exited = run (waitUntil p deadline CancelToken.never)
      bestEffort "the child is already collected" (dispose p)
      let answers = filterMap snd (seen ++ empty)
      let sent = filter ((_, answer) => isSome answer) seen
      expectEqual
        (
          [],
          Ok ("Drained " ++ fold (acc (message, _) => message ++ acc) "" sent),
          (True, True, True),
          "Ok ()",
          "Ok (ChildExited (Exited 0))",
        )
        (
          take 3 (filter (a => not (startsWith "Ok (Written " a)) answers),
          drainedText (mapErr debug echoed),
          (
            not (isEmpty sent),
            length sent < length seen,
            any ((_, answer) => isSome answer) empty,
          ),
          debug closed,
          debug exited,
        )
    _ => fail "the child did not start"

-- A megabyte written to the end, which a child that was not yet reading
-- would not allow, and then a write of 4 MiB, 64 chunks, in a region that is
-- cut a few steps in: whether that write answered.
pacedWriteCut : Process p -> Deadline -> Async <Clock, Exec p | e> Bool
pacedWriteCut p deadline = scope (owner => defer
  _ <- writeUntil p (encodeUtf8 (repeat 1048576 "x")) deadline CancelToken.never
  done <- liftIO (_ => Ref False)
  stop <- liftIO (_ => newEvent ())
  Scope.spawn owner (pacer done)
  Scope.spawn
    owner
    (deferThen (idle 4) (_ => liftIO (_ => setEventInPlace stop)))
  answer <- until
    (waitEvent stop)
    (writeUntil p (encodeUtf8 (repeat 4194304 "x")) deadline CancelToken.never)
  liftIO (_ => done := True)
  deferPure (isSome answer))

-- The child counts what it is sent.  With the pacer it has emptied the pipe
-- by each look of the writer, so the writer never parks and only the test of
-- each look can end it.  The region is cut within sixteen looks, and a look
-- writes at most 64 KiB, so more than the first megabyte and one more at the
-- child is chunks written by a cancelled task.
test "a pipe write sends no further chunk once its task is cancelled, though the pipe takes every chunk at once" =
  let deadline = run (Deadline.after (millis 5000))
  let opts = pipedOptions ["-c", "wc -c"]
  match run (startUntil "/bin/sh" opts deadline CancelToken.never)
    Ok (Started p) =>
      let answered = run (pacedWriteCut p deadline)
      let closed = closeStdin p
      let counted =
        run (drainUntil p ChildStdout None deadline CancelToken.never)
      let exited = run (waitUntil p deadline CancelToken.never)
      bestEffort "the child is already collected" (dispose p)
      let arrived = match counted
        Ok (Drained b) =>
          optionOr (0 - 1) (andThen (decodeUtf8 b) (s => Int.parse (trim s)))
        _ => 0 - 1
      expectEqual
        (False, [], "Ok ()", "Ok (ChildExited (Exited 0))")
        (
          answered,
          filter (n => n < 1048576 || n > 2097152) [arrived],
          debug closed,
          debug exited,
        )
    _ => fail "the child did not start"

test "a wait begun by a cancelled task does not collect a child that has exited" =
  let deadline = run (Deadline.after (millis 5000))
  let opts = { options | arguments = ["-c", "exit 3"] }
  match run (startUntil "/bin/sh" opts deadline CancelToken.never)
    Ok (Started p) =>
      let watched = length (exitWaits p)
      run (awaitAny (exitWaits p))
      let cut = run (cancelledBefore (waitUntil p deadline CancelToken.never))
      -- a collected child has no exit left to watch
      let uncollected = length (exitWaits p)
      let exited = run (waitUntil p deadline CancelToken.never)
      bestEffort "the child is already collected" (dispose p)
      expectEqual
        (1, None, 1, "Ok (ChildExited (Exited 3))")
        (watched, map debug cut, uncollected, debug exited)
    _ => fail "the child did not start"

-- Starts a shell that creates `marker`, in a task that is already cancelled;
-- whether the start answered, and whether the child ran.
startCancelled : String -> Deadline -> <Clock, Exec, FileRead> (Bool, Bool)
startCancelled marker deadline =
  let opts = { options | arguments = ["-c", ": > \"$1\"", "sh", marker] }
  let cut =
    run (cancelledBefore (startUntil "/bin/sh" opts deadline CancelToken.never))
  run (sleep (millis 300))
  (isSome cut, fileExists marker)

-- With a deadline already passed, a start answers at once without parking, so
-- only the check at its beginning can end a cancelled task there.
test "a start begun by a cancelled task answers nothing and starts no child" =
  expectEqual
    (Ok [(False, False), (False, False)])
    (withTempDir "medaka-process-async-before" (dir => [
      startCancelled "\{dir}/expired" (deadlineIn -1),
      startCancelled "\{dir}/live" (deadlineIn boundMs),
    ]))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "run" false) (mem "sleep" false) (mem "liftIO" false) (mem "yield" false) (mem "concurrent" false) (mem "await" false) (mem "until" false) (mem "timeout" false) (mem "waitEvent" false) (mem "newEvent" false) (mem "setEventInPlace" false) (mem "awaitAny" false) (mem "finally" false))))
(DUse false (UseAlias ("async") "Async"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "take" false))))
(DUse false (UseGroup ("process") ((mem "SpawnOptions" true) (mem "PipeChoice" true) (mem "GroupChoice" true) (mem "ExitStatus" true) (mem "OutputStream" true) (mem "ProcessError" true) (mem "closeStdin" false) (mem "dispose" false) (mem "submit" false) (mem "abortStart" false) (mem "LaunchProgress" true) (mem "StartError" true) (mem "ProcessSignal" true) (mem "signal" false) (mem "rootDir" false) (mem "workDirAt" false) (mem "workDirPath" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("process_async") ((mem "startUntil" false) (mem "waitUntil" false) (mem "WaitResult" true) (mem "readUntil" false) (mem "ReadResult" true) (mem "writeUntil" false) (mem "WriteResult" true) (mem "StartResult" true) (mem "LaunchStop" true) (mem "terminateUntil" false) (mem "StopResult" true) (mem "exitWaits" false) (mem "drainUntil" false) (mem "DrainResult" true))))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false) (mem "decodeUtf8" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "repeat" false) (mem "startsWith" false) (mem "trim" false))))
(DUse false (UseGroup ("fs") ((mem "withTempDir" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false) (mem "toMillis" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectTrue" false) (mem "fail" false) (mem "labelFail" false))))
(DTypeSig false "options" (TyCon "SpawnOptions"))
(DFunDef false "options" () (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit)) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "pipedOptions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SpawnOptions")))
(DFunDef false "pipedOptions" ((PVar "args")) (ERecordUpdate (EVar "options") ((fa "arguments" (EVar "args")) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Piped")))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EApp (EVar "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "how a read, a write, a wait and a stop ended can be compared and printed" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LString "ReadTimedOut")) (ELit (LString "WriteTimedOut 2")) (ELit (LString "ChildExited (Exited 3)")) (ELit (LString "Killed (Signalled 9 False)"))))) (ETuple (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0)))) (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0))))) (EBinOp "/=" (EApp (EVar "Written") (ELit (LInt 4))) (EApp (EVar "WriteTimedOut") (ELit (LInt 4))))) (EBinOp "/=" (EVar "ReadCancelled") (EVar "EndOfStream"))) (EBinOp "/=" (EApp (EVar "Stopped") (EApp (EVar "Exited") (ELit (LInt 0)))) (EVar "KillTimedOut"))) (EListLit (EApp (EVar "debug") (EVar "ReadTimedOut")) (EApp (EVar "debug") (EApp (EVar "WriteTimedOut") (ELit (LInt 2)))) (EApp (EVar "debug") (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 3))))) (EApp (EVar "debug") (EApp (EVar "Killed") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False"))))))))
(DTest false "cancel tokens retain cancellation" (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "before") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token"))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True"))) (ETuple (EVar "before") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")))))))
(DTest false "cancel takes priority over an expired deadline" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoLet false false (PVar "result") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "token")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Ok" (PCon "StartCancelled" (PCon "LaunchStopped"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "expired deadline stops before submission" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "result") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchStopped"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "deadline wait remains absolute after delayed scheduling" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "Deadline.expiredNow") (EVar "deadline"))))))
(DTest false "launch transfers an owner and observes direct child exit" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "outcome") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "startAndWait" (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/true")) (Some "e"))) (TyCon "Bool"))))
(DFunDef false "startAndWait" ((PVar "deadline")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "outcome")) (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "exited")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (ETuple (EVar "exited") (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (arm PWild () (EApp (EVar "deferPure") (EVar "False")))))))
(DTest false "more tasks than the launch queue holds all start their program" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 20000)))))) (DoLet false false (PVar "ran") (EApp (EVar "run") (EApp (EVar "concurrent") (EApp (EApp (EVar "replicate") (ELit (LInt 24))) (EApp (EVar "startAndWait") (EVar "deadline")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 24))) (EApp (EApp (EVar "count") (EVar "identity")) (EVar "ran"))))))
(DTest false "a wait watches the child's exit while it runs, and nothing of a collected child" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "outcome") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "read line"))))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "running") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "collected") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "running") (EVar "closed") (EVar "exited") (EVar "collected") (EVar "disposed")) (arm (PTuple (PLit (LInt 1)) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" PWild))) (PLit (LInt 0)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "writes and reads child pipes with exact bytes" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "empty") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "written") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "hello")))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "read") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "empty") (EVar "written") (EVar "closed") (EVar "read") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "Written" (PLit (LInt 0)))) (PCon "Ok" (PCon "Written" (PLit (LInt 5)))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "bytes"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "hello"))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "cancellation wakes a parked read" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "reading") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "token"))))))) (DoLet false false (PVar "read") (EApp (EVar "run") (EVar "reading"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "read") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "ReadCancelled")) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "backpressured write returns its committed prefix on timeout" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "launchDeadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "launchDeadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 100)))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "launchDeadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "launchDeadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteTimedOut" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "backpressured cancellation retains its committed prefix" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "writing") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "yieldSteps" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldSteps" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldSteps") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTest false "continuous writable progress yields to cancellation" (EBlock (DoLet false false (PVar "opts") (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "cat >/dev/null")))) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 10000000))) (ELit (LString "x"))))) (DoLet false false (PVar "cancelTask") (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldSteps") (ELit (LInt 30)))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))) (DoLet false false (PVar "writing") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "cancelTask"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 10000000))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "drainLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Bool")))))
(DFunDef false "drainLaunch" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "drainLaunch" ((PVar "ticket") (PVar "n")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchFailed" PWild)) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchPending")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "cleanupStart" (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyFun (TyCon "Deadline") (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyCon "Bool")))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "Started" (PVar "p"))) (PVar "deadline")) (EBlock (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" PWild)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchCleanupPending" (PVar "ticket") PWild))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartCancelled" (PCon "LaunchCleanupPending" (PVar "ticket") PWild))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartCleanupPending" PWild (PVar "ticket"))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchStopped"))) PWild) (EVar "True"))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartCancelled" (PCon "LaunchStopped"))) PWild) (EVar "True"))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartRejected" PWild)) PWild) (EVar "True"))
(DFunDef false "cleanupStart" (PWild PWild) (EVar "False"))
(DTest false "partial launch outcomes release their owners" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "cleanedStarted") (EApp (EApp (EVar "cleanupStart") (EVar "started")) (EVar "deadline"))) (DoLet false false (PVar "timed") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "cancelled") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartCancelled") (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "rejected") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "ProcessBusy")) (EVar "ticket")))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "stopped") (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EVar "LaunchStopped")))) (EVar "deadline"))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "ProcessBusy")))) (EVar "deadline"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "True") (EVar "True") (EVar "True") (EVar "True") (EVar "True"))) (EListLit (EVar "cleanedStarted") (EVar "timed") (EVar "cancelled") (EVar "rejected") (EVar "stopped") (EVar "refused"))))))
(DTest false "a backpressured worker does not prevent another worker or status progress" (EBlock (DoLet false false (PVar "stalled") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "echo") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "first") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stalled")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "second") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "echo")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (ETuple (EVar "first") (EVar "second")) (arm (PTuple (PCon "Ok" (PCon "Started" (PVar "a"))) (PCon "Ok" (PCon "Started" (PVar "b")))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "progress") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "status") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "offset") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "writing") (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "a")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "outcome")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) () (EApp (EApp (EVar "$setRef") (EVar "offset")) (EVar "n"))) (arm PWild () (ELit LUnit)))))))) (DoLet false false (PVar "concurrent") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "writing"))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "status")) (EVar "True")))))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "b")) (EApp (EVar "encodeUtf8") (ELit (LString "ready")))) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "sent")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "b")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "received")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "progress")) (EBinOp "&&" (EUnOp "!" (EVar "status")) (EMatch (ETuple (EVar "sent") (EVar "received")) (arm (PTuple (PCon "Ok" (PCon "Written" (PLit (LInt 5)))) (PCon "Ok" (PCon "Read" (PVar "bytes")))) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "ready"))))) (arm PWild () (EVar "False")))))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))))))))))))) (DoExpr (EApp (EVar "run") (EVar "concurrent"))) (DoLet false false (PVar "closedA") (EApp (EVar "closeStdin") (EVar "a"))) (DoLet false false (PVar "closedB") (EApp (EVar "closeStdin") (EVar "b"))) (DoLet false false (PVar "observed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "a")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exitedA") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "a")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exitedB") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "b")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposedA") (EApp (EVar "dispose") (EVar "a"))) (DoLet false false (PVar "disposedB") (EApp (EVar "dispose") (EVar "b"))) (DoExpr (EMatch (ETuple (EVar "observed") (EVar "exitedA") (EVar "exitedB") (EVar "disposedA") (EVar "disposedB") (EVar "closedA") (EVar "closedB")) (arm (PTuple (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EUnOp "!" (EVar "progress")) (EUnOp "!" (EVar "status"))) (EBinOp ">" (EUnOp "!" (EVar "offset")) (ELit (LInt 0)))) (EBinOp "<" (EUnOp "!" (EVar "offset")) (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EUnOp "!" (EVar "offset"))))))) (arm PWild () (EVar "False")))))) (arm PWild () (EBlock (DoLet false false (PVar "cleanupDeadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false PWild (EApp (EApp (EVar "cleanupStart") (EVar "first")) (EVar "cleanupDeadline"))) (DoLet false false PWild (EApp (EApp (EVar "cleanupStart") (EVar "second")) (EVar "cleanupDeadline"))) (DoExpr (EVar "False")))))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "sleeper" (TyCon "SpawnOptions"))
(DFunDef false "sleeper" () (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "30")))))))
(DTypeSig false "boundMs" (TyCon "Int"))
(DFunDef false "boundMs" () (ELit (LInt 5000)))
(DTypeSig false "deadlineIn" (TyFun (TyCon "Int") (TyEffect ("Clock") (Some "e") (TyCon "Deadline"))))
(DFunDef false "deadlineIn" ((PVar "ms")) (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "ms")))))
(DTypeSig false "reapAfterStop" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Unit")))))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Stopped" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Killed" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" ((PVar "p") PWild) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child may already be gone"))) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Kill")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the wait only reaps; dispose reports whether the child ended"))) (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (EVar "CancelToken.never")))))))
(DTypeSig false "stopAndDispose" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit"))))))))
(DFunDef false "stopAndDispose" ((PVar "p") (PVar "graceMs") (PVar "deadline")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "Instant.now") (ELit LUnit))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (EVar "graceMs"))) (EVar "deadline")))) (DoLet false false (PVar "ms") (EApp (EVar "toMillis") (EApp (EVar "Instant.elapsed") (EVar "t0")))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EVar "stopped"))) (DoExpr (ETuple (EVar "stopped") (EVar "ms") (EApp (EVar "dispose") (EVar "p"))))))
(DTypeSig false "stopSleeper" (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" "/bin/sleep")) None (TyApp (TyCon "Option") (TyCon "StopResult")))))
(DFunDef false "stopSleeper" ((PVar "graceMs")) (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sleep"))) (EVar "sleeper")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EVar "deadline")) (arm (PTuple (PCon "Ok" (PVar "result")) PWild (PCon "Ok" PWild)) () (EApp (EVar "Some") (EVar "result"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))))
(DTest false "terminate on a disposed handle is ProcessClosed" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 100)))) (EVar "deadline")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "exited") (EVar "disposed") (EVar "stopped")) (arm (PTuple (PCon "Ok" (PCon "ChildExited" PWild)) (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "True")) (arm PWild () (EVar "False"))))))) (arm PWild () (EApp (EVar "expectTrue") (EVar "False")))))))
(DTest false "a child that honours Terminate within grace is Stopped" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 2000))) (arm (PCon "Some" (PCon "Stopped" (PCon "Signalled" PWild PWild))) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTest false "zero grace goes straight to Kill" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 0))) (arm (PCon "Some" (PCon "Killed" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "stubborn" (TyCon "SpawnOptions"))
(DFunDef false "stubborn" () (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "trap '' TERM; echo ready; exec sleep 30")))) (fa "stdout" (EVar "Piped")) (fa "group" (EVar "OwnGroup")))))
(DTypeSig false "stopStubborn" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "StopResult") (TyCon "Int"))))))
(DFunDef false "stopStubborn" ((PTuple (PVar "deadlineMs") (PVar "graceMs"))) (EBlock (DoLet false false (PVar "start") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (EVar "start")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "start")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Read" PWild)) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EApp (EVar "deadlineIn") (EVar "deadlineMs"))) (arm (PTuple (PCon "Ok" (PCon "KillTimedOut")) (PVar "ms") PWild) () (EApp (EVar "Ok") (ETuple (EVar "KillTimedOut") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ETuple (EVar "result") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Err" PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms, then dispose failed"))))) (arm (PTuple (PCon "Err" PWild) PWild PWild) () (EApp (EVar "Err") (ELit (LString "the stop answered an error")))))) (arm PWild () (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (ELit (LInt 0))) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple PWild PWild (PVar "disposed")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is being abandoned"))) (EVar "disposed"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child never reported ready within ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "boundMs")))) (ELit (LString " ms"))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
(DTypeSig false "showStatus" (TyFun (TyCon "ExitStatus") (TyCon "String")))
(DFunDef false "showStatus" ((PCon "Exited" (PVar "code"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Exited ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ""))))
(DFunDef false "showStatus" ((PCon "Signalled" (PVar "sig") (PVar "core"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Signalled ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sig")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "core")))) (ELit (LString ""))))
(DTypeSig false "showResult" (TyFun (TyCon "StopResult") (TyCon "String")))
(DFunDef false "showResult" ((PCon "Stopped" (PVar "status"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Stopped ")) (EApp (EVar "$core.display") (EApp (EVar "showStatus") (EVar "status")))) (ELit (LString ""))))
(DFunDef false "showResult" ((PCon "Killed" (PVar "status"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Killed ")) (EApp (EVar "$core.display") (EApp (EVar "showStatus") (EVar "status")))) (ELit (LString ""))))
(DFunDef false "showResult" ((PCon "KillTimedOut")) (ELit (LString "KillTimedOut")))
(DTest false "the Terminate grace wait ends at the caller deadline" (EBlock (DoLet false false (PVar "grace") (ELit (LInt 10000))) (DoExpr (EMatch (EApp (EVar "stopStubborn") (ETuple (ELit (LInt 1000)) (EVar "grace"))) (arm (PCon "Ok" (PTuple (PVar "result") (PVar "ms"))) () (EApp (EApp (EVar "labelFail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms")))) (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Killed" PWild) () (EBinOp "<" (EVar "ms") (EVar "grace"))) (arm PWild () (EVar "False")))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))))
(DTest false "an expired deadline still observes the child reaped by Kill" (EMatch (EApp (EVar "stopStubborn") (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)))) (arm (PCon "Ok" (PTuple (PVar "result") (PVar "ms"))) () (EApp (EApp (EVar "labelFail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms")))) (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Killed" PWild) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "drainShell" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) None)) (TyCon "Unit"))) (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DrainResult"))))))))
(DFunDef false "drainShell" ((PVar "script") (PVar "limit") (PVar "ms") (PVar "prepare")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (EVar "script"))) (fa "stdout" (EVar "Piped"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "ms"))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "drained") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "prepare") (EVar "token")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "limit")) (EVar "deadline")) (EVar "token")))))))))) (DoLet false false (PVar "later") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is killed only to clean up"))) (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "later"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "drained"))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
(DTypeSig false "cancelledLaunch" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("Clock" "Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "cancelledLaunch" ((PVar "dir") (PVar "turns")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; : > \"$1\"")) (ELit (LString "sh")) (EApp (EApp (EVar "markerOf") (EVar "dir")) (EVar "turns"))))))) (DoLet false false (PVar "outcome") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldSteps") (EVar "turns"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))))))))) (DoExpr (EMatch (EVar "outcome") (arm (PCon "None") () (EApp (EVar "Ok") (ELit (LString "cancelled")))) (arm (PCon "Some" (PCon "Ok" (PCon "Started" (PVar "p")))) () (EMatch (ETuple (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "deadline"))) (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "Killed" PWild)) (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ELit (LString "started, and stopped by its owner")))) (arm (PTuple (PVar "stopped") (PVar "disposed")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "started, then ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "stopped")))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "disposed")))) (ELit (LString ""))))))) (arm (PCon "Some" (PCon "Ok" PWild)) () (EApp (EVar "Err") (ELit (LString "stopped by its deadline or token")))) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "failed: ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "e")))) (ELit (LString "")))))))))
(DTypeSig false "markerOf" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "markerOf" ((PVar "dir") (PVar "turns")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/ran-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "turns")))) (ELit (LString ""))))
(DTypeSig false "launchesCutAt" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "String") (TyEffect ("Clock" "Exec" "FileRead") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "launchesCutAt" ((PVar "cuts") (PVar "dir")) (EBlock (DoLet false false (PVar "ended") (EApp (EApp (EVar "map") (EApp (EVar "cancelledLaunch") (EVar "dir"))) (EVar "cuts"))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 700)))))) (DoExpr (ETuple (EApp (EApp (EVar "filter") (EVar "isErr")) (EVar "ended")) (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "map") (EApp (EVar "markerOf") (EVar "dir"))) (EVar "cuts")))))))
(DTest false "a launch whose task is cancelled leaves no child running, whenever the cancellation arrives" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EListLit) (EListLit)))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-cancel"))) (EApp (EVar "launchesCutAt") (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))))
(DTypeSig false "stopWhileCancelled" (TyFun (TyCon "Unit") (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "stopWhileCancelled" (PWild) (EBlock (DoLet false false (PVar "start") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (EVar "start")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "ready") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "start")) (EVar "CancelToken.never")))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 300)))) (EApp (EVar "deadlineIn") (EVar "boundMs")))))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EApp (EApp (EVar "optionOr") (EApp (EVar "Ok") (EVar "KillTimedOut"))) (EVar "stopped")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (ETuple (EVar "ready") (EVar "stopped")) (arm (PTuple (PCon "Ok" (PCon "Read" PWild)) (PCon "Some" (PCon "Ok" (PCon "Killed" PWild)))) () (EApp (EVar "Ok") (ELit (LString "killed")))) (arm (PTuple (PCon "Ok" (PCon "Read" PWild)) (PCon "None")) () (EApp (EVar "Err") (ELit (LString "the stop was cancelled, and the child left running")))) (arm (PTuple (PCon "Ok" (PCon "Read" PWild)) (PCon "Some" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the stop answered ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString ""))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child never reported ready")))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
(DTest false "a stop goes on to the kill though the task that asked for it is cancelled meanwhile" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "killed")))) (EApp (EVar "stopWhileCancelled") (ELit LUnit))))
(DTest false "a launch into a missing directory names it" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoExpr (EMatch (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-gone"))) (ELam ((PVar "dir")) (EApp (EVar "workDirAt") (EVar "dir")))) (arm (PCon "Ok" (PCon "Ok" (PVar "gone"))) () (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "workDir" (EVar "gone"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "could not start the program: entering its working directory failed: ")) (EApp (EVar "$core.display") (EApp (EVar "workDirPath") (EVar "gone")))) (ELit (LString ": no such file or directory")))) (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "display") (EVar "e"))) (arm (PCon "Ok" PWild) () (ELit (LString "the launch did not fail")))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no removed directory: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "other")))) (ELit (LString "")))))))))
(DTest false "a launch carries many arguments, many variables and a long argument" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "script") (ELit (LString "[ $# -eq 301 ] && [ ${#1} -eq 100000 ] && [ \"$V299\" = y ]"))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "x")))) (EApp (EApp (EVar "replicate") (ELit (LInt 300))) (ELit (LString "a"))))) (fa "environment" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "V")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))) (ELit (LString "y"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) false)))))) (DoLet false false (PVar "result") (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EMatch (EApp (EVar "dispose") (EVar "p")) (arm (PCon "Ok" PWild) () (EApp (EVar "debug") (EVar "exited"))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "dispose failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "e")))) (ELit (LString "")))))))) (arm (PCon "Ok" PWild) () (ELit (LString "the launch ended without a child"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "debug") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "WaitResult"))))) (EVar "result")))))
(DTypeSig false "drainedText" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DrainResult")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "drainedText" ((PVar "r")) (ELetGroup ((lgb "text" (clause ((PVar "b")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "identity")) (EApp (EVar "decodeUtf8") (EVar "b")))))) (EMatch (EVar "r") (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainLimited" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainTimedOut" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainTimedOut ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainCancelled" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainCancelled ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))))))
(DTest false "a drain reads a stream to its end" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "Drained hello world")))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))
(DTest false "a drain keeps exactly the limit, and says so only when the child wrote more" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "Drained hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited "))) (EApp (EVar "Ok") (ELit (LString "Drained "))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "true"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))))))
(DTest false "a drain of more than one read's worth answers every byte" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 200005)))) (EMatch (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "head -c 200005 /dev/zero"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EApp (EVar "B.length") (EVar "b")))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EVar "debug") (EVar "other")))))))
(DTest false "a drain stopped by its deadline or its token answers what it had read" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "DrainTimedOut ab"))) (EApp (EVar "Ok") (ELit (LString "DrainCancelled ab"))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 300))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 5000))) (ELam ((PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 200))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))))))
(DTest false "draining both streams in tasks of their own collects a child that fills both" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "head -c 200000 /dev/zero; head -c 150000 /dev/zero >&2")))) (fa "stdout" (EVar "Piped")) (fa "stderr" (EVar "Piped"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10000)))))) (DoLet false false (PVar "token") (EVar "CancelToken.never")) (DoLet false false (PVar "collected") (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "token"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "token")))) (ELam ((PVar "outTask")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStderr")) (EVar "None")) (EVar "deadline")) (EVar "token")))) (ELam ((PVar "errTask")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "ended")) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "outTask"))) (ELam ((PVar "out")) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "errTask"))) (ELam ((PVar "err")) (EApp (EVar "deferPure") (ETuple (EVar "ended") (EVar "out") (EVar "err")))))))))))))))) (DoLet false false (PVar "answer") (EApp (EVar "Async.run") (EVar "run"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "answer") (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" (PCon "Drained" (PVar "out"))) (PCon "Ok" (PCon "Drained" (PVar "err")))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "B.length") (EVar "out")) (EApp (EVar "B.length") (EVar "err"))))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EVar "debug") (EVar "other")))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 200000)) (ELit (LInt 150000))))) (EVar "collected")))))
(DTest false "a read begun by a cancelled task takes nothing of the output already waiting" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "printf waiting"))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoLet false false (PVar "kept") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "Ok (ChildExited (Exited 0))")) (EVar "None") (EApp (EVar "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "Read") (EApp (EVar "encodeUtf8") (ELit (LString "waiting"))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "ReadResult")))))) (ETuple (EApp (EVar "debug") (EVar "exited")) (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cut")) (EApp (EVar "debug") (EVar "kept"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTest false "a write begun by a cancelled task sends nothing though the pipe has room" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoLet false false (PVar "cutEmpty") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoLet false false (PVar "sent") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "kept")))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None")) (ELit (LString "Ok (Written 4)")) (ELit (LString "Ok ()")) (EApp (EVar "Ok") (ELit (LString "Drained kept"))) (ELit (LString "Ok (ChildExited (Exited 0))")))) (ETuple (ETuple (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cut")) (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cutEmpty"))) (EApp (EVar "debug") (EVar "sent")) (EApp (EVar "debug") (EVar "closed")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "echoed"))) (EApp (EVar "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTypeSig false "cutWrite" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "cutWrite" ((PVar "owner") (PVar "p") (PVar "deadline") (PTuple (PVar "cut") (PVar "wait"))) (ELet false (PVar "tag") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "cut")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "wait")))) (ELit (LString "]"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (EVar "tag"))) (EVar "deadline")) (EVar "CancelToken.never")))))) (ELam ((PVar "answer")) (EApp (EVar "deferPure") (EMatch (EVar "answer") (arm (PCon "Some" (PCon "Ok" (PCon "Written" PWild))) () (EApp (EVar "Some") (EVar "tag"))) (arm PWild () (EVar "None"))))))))))))
(DTypeSig false "cutWrites" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "cutWrites" ((PVar "owner") (PVar "p") (PVar "deadline") (PVar "turns")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EApp (EVar "deferPure") (EVar "seen"))) (clause ((PCons (PVar "at") (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "cutWrite") (EVar "owner")) (EVar "p")) (EVar "deadline")) (EVar "at"))) (ELam ((PVar "tag")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "tag") (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "turns")) (EListLit))))
(DTest false "a pipe write cut at any turn has reached the child exactly when it answered that it finished" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "map") (ELam ((PVar "wait")) (ETuple (EVar "cut") (EVar "wait")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) true))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "cutWrites") (EVar "owner")) (EVar "p")) (EVar "deadline")) (EVar "turns")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EBinOp "++" (ELit (LString "Drained ")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "tag")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "tag")) (EVar "acc")))) (ELit (LString ""))) (EVar "seen")))) (EVar "True") (EVar "True") (ELit (LString "Ok ()")) (ELit (LString "Ok (ChildExited (Exited 0))")))) (ETuple (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "echoed"))) (EApp (EApp (EVar "any") (EVar "isSome")) (EVar "seen")) (EApp (EApp (EVar "any") (EVar "isNone")) (EVar "seen")) (EApp (EVar "debug") (EVar "closed")) (EApp (EVar "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTypeSig false "holdSince" (TyFun (TyCon "Instant") (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Unit")))))
(DFunDef false "holdSince" ((PVar "t0") (PVar "ms")) (ELetGroup ((lgb "go" (clause (PWild) (EIf (EBinOp ">=" (EApp (EVar "toMillis") (EApp (EVar "Instant.elapsed") (EVar "t0"))) (EVar "ms")) (ELit LUnit) (EApp (EVar "go") (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "held" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyEffect ("Clock") None (TyCon "Bool"))))
(DFunDef false "held" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "holdSince") (EApp (EVar "Instant.now") (ELit LUnit))) (ELit (LInt 3)))) (DoExpr (EUnOp "!" (EVar "done")))))
(DTypeSig false "pacer" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "pacer" ((PVar "done")) (ELetGroup ((lgb "go" (clause () (EAnnot (ELam ((PVar "left")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "held") (EVar "done"))))) (ELam ((PVar "over")) (EIf (EBinOp "||" (EVar "over") (EBinOp "<=" (EVar "left") (ELit (LInt 0)))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))))))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))) (EApp (EVar "go") (ELit (LInt 200)))))
(DTypeSig false "spinning" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spinning" ((PVar "rounds")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spinning") (EBinOp "-" (EVar "rounds") (ELit (LInt 1))))))))
(DTypeSig false "tokenWrite" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "tokenWrite" ((PVar "owner") (PVar "p") (PVar "message") (PTuple (PVar "cut") (PVar "wait") (PVar "start"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "None"))))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (EVar "start"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit (LInt 400)))) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (EVar "message"))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "answer")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "got")) (EApp (EVar "Some") (EApp (EVar "debug") (EVar "answer")))))))))))))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "got")))))))))))))))
(DTypeSig false "tokenWrites" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "tokenWrites" ((PVar "owner") (PVar "p") (PVar "tagged") (PVar "turns")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EApp (EVar "deferPure") (EVar "seen"))) (clause ((PCons (PVar "at") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "message") (EIf (EVar "tagged") (EApp (EVar "debug") (EVar "at")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "tokenWrite") (EVar "owner")) (EVar "p")) (EVar "message")) (EVar "at"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EVar "message") (EVar "answer")) (EVar "seen")))))))))) (EApp (EApp (EVar "go") (EVar "turns")) (EListLit))))
(DTest false "a pipe write cancelled with the task that cancels its token does not answer that it was cancelled" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EVar "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "wait")) (EApp (EApp (EVar "map") (ELam ((PVar "start")) (ETuple (EVar "cut") (EVar "wait") (EVar "start")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 20)) true))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "tokenWrites") (EVar "owner")) (EVar "p")) (EVar "True")) (EVar "turns")))))) (DoLet false false (PVar "empty") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "tokenWrites") (EVar "owner")) (EVar "p")) (EVar "False")) (EVar "turns")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "answers") (EApp (EApp (EVar "filterMap") (EVar "snd")) (EBinOp "++" (EVar "seen") (EVar "empty")))) (DoLet false false (PVar "sent") (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EVar "isSome") (EVar "answer")))) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EApp (EVar "Ok") (EBinOp "++" (ELit (LString "Drained ")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "message") PWild)) (EBinOp "++" (EVar "message") (EVar "acc")))) (ELit (LString ""))) (EVar "sent")))) (ETuple (EVar "True") (EVar "True") (EVar "True")) (ELit (LString "Ok ()")) (ELit (LString "Ok (ChildExited (Exited 0))")))) (ETuple (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EApp (EVar "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "Ok (Written "))) (EVar "a"))))) (EVar "answers"))) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "echoed"))) (ETuple (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "sent"))) (EBinOp "<" (EApp (EVar "length") (EVar "sent")) (EApp (EVar "length") (EVar "seen"))) (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EVar "isSome") (EVar "answer")))) (EVar "empty"))) (EApp (EVar "debug") (EVar "closed")) (EApp (EVar "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTypeSig false "pacedWriteCut" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Bool")))))
(DFunDef false "pacedWriteCut" ((PVar "p") (PVar "deadline")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x"))))) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "False"))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "pacer") (EVar "done")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EVar "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 4194304))) (ELit (LString "x"))))) (EVar "deadline")) (EVar "CancelToken.never")))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))))) (ELam (PWild) (EApp (EVar "deferPure") (EApp (EVar "isSome") (EVar "answer"))))))))))))))))))))
(DTest false "a pipe write sends no further chunk once its task is cancelled, though the pipe takes every chunk at once" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "wc -c"))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "answered") (EApp (EVar "run") (EApp (EApp (EVar "pacedWriteCut") (EVar "p")) (EVar "deadline")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "counted") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "arrived") (EMatch (EVar "counted") (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "andThen") (EApp (EVar "decodeUtf8") (EVar "b"))) (ELam ((PVar "s")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "s"))))))) (arm PWild () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EListLit) (ELit (LString "Ok ()")) (ELit (LString "Ok (ChildExited (Exited 0))")))) (ETuple (EVar "answered") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1048576))) (EBinOp ">" (EVar "n") (ELit (LInt 2097152)))))) (EListLit (EVar "arrived"))) (EApp (EVar "debug") (EVar "closed")) (EApp (EVar "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTest false "a wait begun by a cancelled task does not collect a child that has exited" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 3"))))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "watched") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoExpr (EApp (EVar "run") (EApp (EVar "awaitAny") (EApp (EVar "exitWaits") (EVar "p"))))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoLet false false (PVar "uncollected") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EVar "None") (ELit (LInt 1)) (ELit (LString "Ok (ChildExited (Exited 3))")))) (ETuple (EVar "watched") (EApp (EApp (EVar "map") (EVar "debug")) (EVar "cut")) (EVar "uncollected") (EApp (EVar "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTypeSig false "startCancelled" (TyFun (TyCon "String") (TyFun (TyCon "Deadline") (TyEffect ("Clock" "Exec" "FileRead") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "startCancelled" ((PVar "marker") (PVar "deadline")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString ": > \"$1\"")) (ELit (LString "sh")) (EVar "marker")))))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 300)))))) (DoExpr (ETuple (EApp (EVar "isSome") (EVar "cut")) (EApp (EVar "fileExists") (EVar "marker"))))))
(DTest false "a start begun by a cancelled task answers nothing and starts no child" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (EVar "False") (EVar "False")) (ETuple (EVar "False") (EVar "False"))))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-before"))) (ELam ((PVar "dir")) (EListLit (EApp (EApp (EVar "startCancelled") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/expired")))) (EApp (EVar "deadlineIn") (ELit (LInt -1)))) (EApp (EApp (EVar "startCancelled") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/live")))) (EApp (EVar "deadlineIn") (EVar "boundMs"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "run" false) (mem "sleep" false) (mem "liftIO" false) (mem "yield" false) (mem "concurrent" false) (mem "await" false) (mem "until" false) (mem "timeout" false) (mem "waitEvent" false) (mem "newEvent" false) (mem "setEventInPlace" false) (mem "awaitAny" false) (mem "finally" false))))
(DUse false (UseAlias ("async") "Async"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "replicate" false) (mem "take" false))))
(DUse false (UseGroup ("process") ((mem "SpawnOptions" true) (mem "PipeChoice" true) (mem "GroupChoice" true) (mem "ExitStatus" true) (mem "OutputStream" true) (mem "ProcessError" true) (mem "closeStdin" false) (mem "dispose" false) (mem "submit" false) (mem "abortStart" false) (mem "LaunchProgress" true) (mem "StartError" true) (mem "ProcessSignal" true) (mem "signal" false) (mem "rootDir" false) (mem "workDirAt" false) (mem "workDirPath" false))))
(DUse false (UseGroup ("async" "cancel_token") ((mem "CancelToken" false))))
(DUse false (UseAlias ("async" "cancel_token") "CancelToken"))
(DUse false (UseGroup ("async" "scope") ((mem "Scope" false) (mem "scope" false))))
(DUse false (UseAlias ("async" "scope") "Scope"))
(DUse false (UseGroup ("async" "deadline") ((mem "Deadline" false))))
(DUse false (UseAlias ("async" "deadline") "Deadline"))
(DUse false (UseGroup ("process_async") ((mem "startUntil" false) (mem "waitUntil" false) (mem "WaitResult" true) (mem "readUntil" false) (mem "ReadResult" true) (mem "writeUntil" false) (mem "WriteResult" true) (mem "StartResult" true) (mem "LaunchStop" true) (mem "terminateUntil" false) (mem "StopResult" true) (mem "exitWaits" false) (mem "drainUntil" false) (mem "DrainResult" true))))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false) (mem "decodeUtf8" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "repeat" false) (mem "startsWith" false) (mem "trim" false))))
(DUse false (UseGroup ("fs") ((mem "withTempDir" false))))
(DUse false (UseGroup ("time" "instant") ((mem "Instant" false))))
(DUse false (UseAlias ("time" "instant") "Instant"))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false) (mem "toMillis" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectTrue" false) (mem "fail" false) (mem "labelFail" false))))
(DTypeSig false "options" (TyCon "SpawnOptions"))
(DFunDef false "options" () (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit)) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "pipedOptions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SpawnOptions")))
(DFunDef false "pipedOptions" ((PVar "args")) (ERecordUpdate (EVar "options") ((fa "arguments" (EVar "args")) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Piped")))))
(DTypeSig false "idle" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "idle" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EApp (EMethodRef "deferPure") (ELit LUnit))) (ELam (PWild) (EApp (EVar "idle") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "cancelledBefore" (TyFun (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "cancelledBefore" ((PVar "operation")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (ELit (LInt 6)))) (ELam (PWild) (EVar "operation")))))))))
(DTest false "how a read, a write, a wait and a stop ended can be compared and printed" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LString "ReadTimedOut")) (ELit (LString "WriteTimedOut 2")) (ELit (LString "ChildExited (Exited 3)")) (ELit (LString "Killed (Signalled 9 False)"))))) (ETuple (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0)))) (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0))))) (EBinOp "/=" (EApp (EVar "Written") (ELit (LInt 4))) (EApp (EVar "WriteTimedOut") (ELit (LInt 4))))) (EBinOp "/=" (EVar "ReadCancelled") (EVar "EndOfStream"))) (EBinOp "/=" (EApp (EVar "Stopped") (EApp (EVar "Exited") (ELit (LInt 0)))) (EVar "KillTimedOut"))) (EListLit (EApp (EMethodRef "debug") (EVar "ReadTimedOut")) (EApp (EMethodRef "debug") (EApp (EVar "WriteTimedOut") (ELit (LInt 2)))) (EApp (EMethodRef "debug") (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 3))))) (EApp (EMethodRef "debug") (EApp (EVar "Killed") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False"))))))))
(DTest false "cancel tokens retain cancellation" (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "before") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token"))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True"))) (ETuple (EVar "before") (EApp (EVar "CancelToken.isCancelledNow") (EVar "token")))))))
(DTest false "cancel takes priority over an expired deadline" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoExpr (EApp (EVar "run") (EApp (EVar "CancelToken.cancel") (EVar "token")))) (DoLet false false (PVar "result") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "token")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Ok" (PCon "StartCancelled" (PCon "LaunchStopped"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "expired deadline stops before submission" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "result") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchStopped"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "deadline wait remains absolute after delayed scheduling" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "Deadline.expiredNow") (EVar "deadline"))))))
(DTest false "launch transfers an owner and observes direct child exit" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "outcome") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "startAndWait" (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/true")) (Some "e"))) (TyCon "Bool"))))
(DFunDef false "startAndWait" ((PVar "deadline")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "outcome")) (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "exited")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (ETuple (EVar "exited") (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (arm PWild () (EApp (EMethodRef "deferPure") (EVar "False")))))))
(DTest false "more tasks than the launch queue holds all start their program" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 20000)))))) (DoLet false false (PVar "ran") (EApp (EVar "run") (EApp (EVar "concurrent") (EApp (EApp (EVar "replicate") (ELit (LInt 24))) (EApp (EVar "startAndWait") (EVar "deadline")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 24))) (EApp (EApp (EDictApp "count") (EVar "identity")) (EVar "ran"))))))
(DTest false "a wait watches the child's exit while it runs, and nothing of a collected child" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "outcome") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "read line"))))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "running") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "collected") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "running") (EVar "closed") (EVar "exited") (EVar "collected") (EVar "disposed")) (arm (PTuple (PLit (LInt 1)) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" PWild))) (PLit (LInt 0)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "writes and reads child pipes with exact bytes" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "empty") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "written") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "hello")))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "read") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EMethodRef "empty") (EVar "written") (EVar "closed") (EVar "read") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "Written" (PLit (LInt 0)))) (PCon "Ok" (PCon "Written" (PLit (LInt 5)))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "bytes"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "hello"))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "cancellation wakes a parked read" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "reading") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "token"))))))) (DoLet false false (PVar "read") (EApp (EVar "run") (EVar "reading"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "read") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "ReadCancelled")) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "backpressured write returns its committed prefix on timeout" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "launchDeadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "launchDeadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 100)))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "launchDeadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "launchDeadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteTimedOut" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EDictApp "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "backpressured cancellation retains its committed prefix" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "writing") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token")))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EDictApp "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "yieldSteps" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldSteps" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldSteps") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTest false "continuous writable progress yields to cancellation" (EBlock (DoLet false false (PVar "opts") (ERecordCreate "SpawnOptions" ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "cat >/dev/null")))) (fa "workDir" (EVar "rootDir")) (fa "environment" (EListLit)) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 10000000))) (ELit (LString "x"))))) (DoLet false false (PVar "cancelTask") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldSteps") (ELit (LInt 30)))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))) (DoLet false false (PVar "writing") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "cancelTask"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))))) (DoLet false false (PVar "written") (EApp (EVar "run") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 10000000))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "drainLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Bool")))))
(DFunDef false "drainLaunch" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "drainLaunch" ((PVar "ticket") (PVar "n")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchFailed" PWild)) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchPending")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "cleanupStart" (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyFun (TyCon "Deadline") (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyCon "Bool")))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "Started" (PVar "p"))) (PVar "deadline")) (EBlock (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" PWild)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchCleanupPending" (PVar "ticket") PWild))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartCancelled" (PCon "LaunchCleanupPending" (PVar "ticket") PWild))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartCleanupPending" PWild (PVar "ticket"))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchStopped"))) PWild) (EVar "True"))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartCancelled" (PCon "LaunchStopped"))) PWild) (EVar "True"))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartRejected" PWild)) PWild) (EVar "True"))
(DFunDef false "cleanupStart" (PWild PWild) (EVar "False"))
(DTest false "partial launch outcomes release their owners" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "cleanedStarted") (EApp (EApp (EVar "cleanupStart") (EVar "started")) (EVar "deadline"))) (DoLet false false (PVar "timed") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "cancelled") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartCancelled") (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "rejected") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "ProcessBusy")) (EVar "ticket")))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "stopped") (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EVar "LaunchStopped")))) (EVar "deadline"))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "ProcessBusy")))) (EVar "deadline"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "True") (EVar "True") (EVar "True") (EVar "True") (EVar "True"))) (EListLit (EVar "cleanedStarted") (EVar "timed") (EVar "cancelled") (EVar "rejected") (EVar "stopped") (EVar "refused"))))))
(DTest false "a backpressured worker does not prevent another worker or status progress" (EBlock (DoLet false false (PVar "stalled") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "echo") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "first") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stalled")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "second") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "echo")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "result") (EMatch (ETuple (EVar "first") (EVar "second")) (arm (PTuple (PCon "Ok" (PCon "Started" (PVar "a"))) (PCon "Ok" (PCon "Started" (PVar "b")))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "run") (EApp (EVar "CancelToken.new") (ELit LUnit)))) (DoLet false false (PVar "progress") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "status") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "offset") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "writing") (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "a")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "outcome")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) () (EApp (EApp (EVar "$setRef") (EVar "offset")) (EVar "n"))) (arm PWild () (ELit LUnit)))))))) (DoLet false false (PVar "concurrent") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EVar "writing"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "status")) (EVar "True")))))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "b")) (EApp (EVar "encodeUtf8") (ELit (LString "ready")))) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "sent")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "b")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam ((PVar "received")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "progress")) (EBinOp "&&" (EUnOp "!" (EVar "status")) (EMatch (ETuple (EVar "sent") (EVar "received")) (arm (PTuple (PCon "Ok" (PCon "Written" (PLit (LInt 5)))) (PCon "Ok" (PCon "Read" (PVar "bytes")))) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "ready"))))) (arm PWild () (EVar "False")))))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))))))))))))) (DoExpr (EApp (EVar "run") (EVar "concurrent"))) (DoLet false false (PVar "closedA") (EApp (EVar "closeStdin") (EVar "a"))) (DoLet false false (PVar "closedB") (EApp (EVar "closeStdin") (EVar "b"))) (DoLet false false (PVar "observed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "a")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exitedA") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "a")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exitedB") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "b")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposedA") (EApp (EVar "dispose") (EVar "a"))) (DoLet false false (PVar "disposedB") (EApp (EVar "dispose") (EVar "b"))) (DoExpr (EMatch (ETuple (EVar "observed") (EVar "exitedA") (EVar "exitedB") (EVar "disposedA") (EVar "disposedB") (EVar "closedA") (EVar "closedB")) (arm (PTuple (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EUnOp "!" (EVar "progress")) (EUnOp "!" (EVar "status"))) (EBinOp ">" (EUnOp "!" (EVar "offset")) (ELit (LInt 0)))) (EBinOp "<" (EUnOp "!" (EVar "offset")) (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EDictApp "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EUnOp "!" (EVar "offset"))))))) (arm PWild () (EVar "False")))))) (arm PWild () (EBlock (DoLet false false (PVar "cleanupDeadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false PWild (EApp (EApp (EVar "cleanupStart") (EVar "first")) (EVar "cleanupDeadline"))) (DoLet false false PWild (EApp (EApp (EVar "cleanupStart") (EVar "second")) (EVar "cleanupDeadline"))) (DoExpr (EVar "False")))))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "sleeper" (TyCon "SpawnOptions"))
(DFunDef false "sleeper" () (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "30")))))))
(DTypeSig false "boundMs" (TyCon "Int"))
(DFunDef false "boundMs" () (ELit (LInt 5000)))
(DTypeSig false "deadlineIn" (TyFun (TyCon "Int") (TyEffect ("Clock") (Some "e") (TyCon "Deadline"))))
(DFunDef false "deadlineIn" ((PVar "ms")) (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "ms")))))
(DTypeSig false "reapAfterStop" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Unit")))))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Stopped" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Killed" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" ((PVar "p") PWild) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child may already be gone"))) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Kill")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the wait only reaps; dispose reports whether the child ended"))) (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (EVar "CancelToken.never")))))))
(DTypeSig false "stopAndDispose" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyFun (TyCon "Deadline") (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit"))))))))
(DFunDef false "stopAndDispose" ((PVar "p") (PVar "graceMs") (PVar "deadline")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "Instant.now") (ELit LUnit))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (EVar "graceMs"))) (EVar "deadline")))) (DoLet false false (PVar "ms") (EApp (EVar "toMillis") (EApp (EVar "Instant.elapsed") (EVar "t0")))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EVar "stopped"))) (DoExpr (ETuple (EVar "stopped") (EVar "ms") (EApp (EVar "dispose") (EVar "p"))))))
(DTypeSig false "stopSleeper" (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" "/bin/sleep")) None (TyApp (TyCon "Option") (TyCon "StopResult")))))
(DFunDef false "stopSleeper" ((PVar "graceMs")) (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sleep"))) (EVar "sleeper")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EVar "deadline")) (arm (PTuple (PCon "Ok" (PVar "result")) PWild (PCon "Ok" PWild)) () (EApp (EVar "Some") (EVar "result"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))))
(DTest false "terminate on a disposed handle is ProcessClosed" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 100)))) (EVar "deadline")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "exited") (EVar "disposed") (EVar "stopped")) (arm (PTuple (PCon "Ok" (PCon "ChildExited" PWild)) (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "True")) (arm PWild () (EVar "False"))))))) (arm PWild () (EApp (EVar "expectTrue") (EVar "False")))))))
(DTest false "a child that honours Terminate within grace is Stopped" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 2000))) (arm (PCon "Some" (PCon "Stopped" (PCon "Signalled" PWild PWild))) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTest false "zero grace goes straight to Kill" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 0))) (arm (PCon "Some" (PCon "Killed" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "stubborn" (TyCon "SpawnOptions"))
(DFunDef false "stubborn" () (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "trap '' TERM; echo ready; exec sleep 30")))) (fa "stdout" (EVar "Piped")) (fa "group" (EVar "OwnGroup")))))
(DTypeSig false "stopStubborn" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "StopResult") (TyCon "Int"))))))
(DFunDef false "stopStubborn" ((PTuple (PVar "deadlineMs") (PVar "graceMs"))) (EBlock (DoLet false false (PVar "start") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (EVar "start")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "start")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Read" PWild)) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EApp (EVar "deadlineIn") (EVar "deadlineMs"))) (arm (PTuple (PCon "Ok" (PCon "KillTimedOut")) (PVar "ms") PWild) () (EApp (EVar "Ok") (ETuple (EVar "KillTimedOut") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ETuple (EVar "result") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Err" PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms, then dispose failed"))))) (arm (PTuple (PCon "Err" PWild) PWild PWild) () (EApp (EVar "Err") (ELit (LString "the stop answered an error")))))) (arm PWild () (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (ELit (LInt 0))) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple PWild PWild (PVar "disposed")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is being abandoned"))) (EVar "disposed"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child never reported ready within ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "boundMs")))) (ELit (LString " ms"))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
(DTypeSig false "showStatus" (TyFun (TyCon "ExitStatus") (TyCon "String")))
(DFunDef false "showStatus" ((PCon "Exited" (PVar "code"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Exited ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "code")))) (ELit (LString ""))))
(DFunDef false "showStatus" ((PCon "Signalled" (PVar "sig") (PVar "core"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Signalled ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sig")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "core")))) (ELit (LString ""))))
(DTypeSig false "showResult" (TyFun (TyCon "StopResult") (TyCon "String")))
(DFunDef false "showResult" ((PCon "Stopped" (PVar "status"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Stopped ")) (EApp (EVar "$core.display") (EApp (EVar "showStatus") (EVar "status")))) (ELit (LString ""))))
(DFunDef false "showResult" ((PCon "Killed" (PVar "status"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Killed ")) (EApp (EVar "$core.display") (EApp (EVar "showStatus") (EVar "status")))) (ELit (LString ""))))
(DFunDef false "showResult" ((PCon "KillTimedOut")) (ELit (LString "KillTimedOut")))
(DTest false "the Terminate grace wait ends at the caller deadline" (EBlock (DoLet false false (PVar "grace") (ELit (LInt 10000))) (DoExpr (EMatch (EApp (EVar "stopStubborn") (ETuple (ELit (LInt 1000)) (EVar "grace"))) (arm (PCon "Ok" (PTuple (PVar "result") (PVar "ms"))) () (EApp (EApp (EVar "labelFail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms")))) (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Killed" PWild) () (EBinOp "<" (EVar "ms") (EVar "grace"))) (arm PWild () (EVar "False")))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))))
(DTest false "an expired deadline still observes the child reaped by Kill" (EMatch (EApp (EVar "stopStubborn") (ETuple (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)))) (arm (PCon "Ok" (PTuple (PVar "result") (PVar "ms"))) () (EApp (EApp (EVar "labelFail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms")))) (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Killed" PWild) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "fail") (EVar "why")))))
(DTypeSig false "drainShell" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "CancelToken") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/sh")) None)) (TyCon "Unit"))) (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DrainResult"))))))))
(DFunDef false "drainShell" ((PVar "script") (PVar "limit") (PVar "ms") (PVar "prepare")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (EVar "script"))) (fa "stdout" (EVar "Piped"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (EVar "ms"))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "drained") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "prepare") (EVar "token")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "limit")) (EVar "deadline")) (EVar "token")))))))))) (DoLet false false (PVar "later") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is killed only to clean up"))) (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "later"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "drained"))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
(DTypeSig false "cancelledLaunch" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("Clock" "Exec") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "cancelledLaunch" ((PVar "dir") (PVar "turns")) (EBlock (DoLet false false (PVar "stop") (EApp (EVar "newEvent") (ELit LUnit))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; : > \"$1\"")) (ELit (LString "sh")) (EApp (EApp (EVar "markerOf") (EVar "dir")) (EVar "turns"))))))) (DoLet false false (PVar "outcome") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldSteps") (EVar "turns"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))))))))) (DoExpr (EMatch (EVar "outcome") (arm (PCon "None") () (EApp (EVar "Ok") (ELit (LString "cancelled")))) (arm (PCon "Some" (PCon "Ok" (PCon "Started" (PVar "p")))) () (EMatch (ETuple (EApp (EVar "run") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "deadline"))) (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "Killed" PWild)) (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ELit (LString "started, and stopped by its owner")))) (arm (PTuple (PVar "stopped") (PVar "disposed")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "started, then ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "stopped")))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "disposed")))) (ELit (LString ""))))))) (arm (PCon "Some" (PCon "Ok" PWild)) () (EApp (EVar "Err") (ELit (LString "stopped by its deadline or token")))) (arm (PCon "Some" (PCon "Err" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "e")))) (ELit (LString "")))))))))
(DTypeSig false "markerOf" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "markerOf" ((PVar "dir") (PVar "turns")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/ran-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "turns")))) (ELit (LString ""))))
(DTypeSig false "launchesCutAt" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "String") (TyEffect ("Clock" "Exec" "FileRead") None (TyTuple (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "launchesCutAt" ((PVar "cuts") (PVar "dir")) (EBlock (DoLet false false (PVar "ended") (EApp (EApp (EMethodRef "map") (EApp (EVar "cancelledLaunch") (EVar "dir"))) (EVar "cuts"))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 700)))))) (DoExpr (ETuple (EApp (EApp (EMethodRef "filter") (EVar "isErr")) (EVar "ended")) (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "map") (EApp (EVar "markerOf") (EVar "dir"))) (EVar "cuts")))))))
(DTest false "a launch whose task is cancelled leaves no child running, whenever the cancellation arrives" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (EListLit) (EListLit)))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-cancel"))) (EApp (EVar "launchesCutAt") (ERangeList (ELit (LInt 0)) (ELit (LInt 7)) true)))))
(DTypeSig false "stopWhileCancelled" (TyFun (TyCon "Unit") (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "stopWhileCancelled" (PWild) (EBlock (DoLet false false (PVar "start") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (EVar "start")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "ready") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "start")) (EVar "CancelToken.never")))) (DoLet false false (PVar "stopped") (EApp (EVar "run") (EApp (EApp (EVar "timeout") (EApp (EVar "millis") (ELit (LInt 50)))) (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 300)))) (EApp (EVar "deadlineIn") (EVar "boundMs")))))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EApp (EApp (EVar "optionOr") (EApp (EVar "Ok") (EVar "KillTimedOut"))) (EVar "stopped")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (ETuple (EVar "ready") (EVar "stopped")) (arm (PTuple (PCon "Ok" (PCon "Read" PWild)) (PCon "Some" (PCon "Ok" (PCon "Killed" PWild)))) () (EApp (EVar "Ok") (ELit (LString "killed")))) (arm (PTuple (PCon "Ok" (PCon "Read" PWild)) (PCon "None")) () (EApp (EVar "Err") (ELit (LString "the stop was cancelled, and the child left running")))) (arm (PTuple (PCon "Ok" (PCon "Read" PWild)) (PCon "Some" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the stop answered ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString ""))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child never reported ready")))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
(DTest false "a stop goes on to the kill though the task that asked for it is cancelled meanwhile" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "killed")))) (EApp (EVar "stopWhileCancelled") (ELit LUnit))))
(DTest false "a launch into a missing directory names it" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoExpr (EMatch (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-gone"))) (ELam ((PVar "dir")) (EApp (EVar "workDirAt") (EVar "dir")))) (arm (PCon "Ok" (PCon "Ok" (PVar "gone"))) () (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "workDir" (EVar "gone"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "could not start the program: entering its working directory failed: ")) (EApp (EVar "$core.display") (EApp (EVar "workDirPath") (EVar "gone")))) (ELit (LString ": no such file or directory")))) (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "display") (EVar "e"))) (arm (PCon "Ok" PWild) () (ELit (LString "the launch did not fail")))))))) (arm (PVar "other") () (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (ELit (LString "no removed directory: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "other")))) (ELit (LString "")))))))))
(DTest false "a launch carries many arguments, many variables and a long argument" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "script") (ELit (LString "[ $# -eq 301 ] && [ ${#1} -eq 100000 ] && [ \"$V299\" = y ]"))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "x")))) (EApp (EApp (EVar "replicate") (ELit (LInt 300))) (ELit (LString "a"))))) (fa "environment" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "V")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))) (ELit (LString "y"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) false)))))) (DoLet false false (PVar "result") (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EMatch (EApp (EVar "dispose") (EVar "p")) (arm (PCon "Ok" PWild) () (EApp (EMethodRef "debug") (EVar "exited"))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "dispose failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "e")))) (ELit (LString "")))))))) (arm (PCon "Ok" PWild) () (ELit (LString "the launch ended without a child"))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "debug") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "WaitResult"))))) (EVar "result")))))
(DTypeSig false "drainedText" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DrainResult")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "drainedText" ((PVar "r")) (ELetGroup ((lgb "text" (clause ((PVar "b")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "identity")) (EApp (EVar "decodeUtf8") (EVar "b")))))) (EMatch (EVar "r") (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainLimited" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainTimedOut" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainTimedOut ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainCancelled" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainCancelled ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))))))
(DTest false "a drain reads a stream to its end" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "Drained hello world")))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))
(DTest false "a drain keeps exactly the limit, and says so only when the child wrote more" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "Drained hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited "))) (EApp (EVar "Ok") (ELit (LString "Drained "))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "true"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))))))
(DTest false "a drain of more than one read's worth answers every byte" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 200005)))) (EMatch (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "head -c 200005 /dev/zero"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EApp (EVar "B.length") (EVar "b")))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EMethodRef "debug") (EVar "other")))))))
(DTest false "a drain stopped by its deadline or its token answers what it had read" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "DrainTimedOut ab"))) (EApp (EVar "Ok") (ELit (LString "DrainCancelled ab"))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 300))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 5000))) (ELam ((PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 200))))) (ELam (PWild) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))))))
(DTest false "draining both streams in tasks of their own collects a child that fills both" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "head -c 200000 /dev/zero; head -c 150000 /dev/zero >&2")))) (fa "stdout" (EVar "Piped")) (fa "stderr" (EVar "Piped"))))) (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 10000)))))) (DoLet false false (PVar "token") (EVar "CancelToken.never")) (DoLet false false (PVar "collected") (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "token"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "token")))) (ELam ((PVar "outTask")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "Scope.spawnTask") (EVar "owner")) (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStderr")) (EVar "None")) (EVar "deadline")) (EVar "token")))) (ELam ((PVar "errTask")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "ended")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "outTask"))) (ELam ((PVar "out")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "errTask"))) (ELam ((PVar "err")) (EApp (EMethodRef "deferPure") (ETuple (EVar "ended") (EVar "out") (EVar "err")))))))))))))))) (DoLet false false (PVar "answer") (EApp (EVar "Async.run") (EVar "run"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "answer") (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" (PCon "Drained" (PVar "out"))) (PCon "Ok" (PCon "Drained" (PVar "err")))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "B.length") (EVar "out")) (EApp (EVar "B.length") (EVar "err"))))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EMethodRef "debug") (EVar "other")))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 200000)) (ELit (LInt 150000))))) (EVar "collected")))))
(DTest false "a read begun by a cancelled task takes nothing of the output already waiting" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "printf waiting"))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoLet false false (PVar "kept") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "Ok (ChildExited (Exited 0))")) (EVar "None") (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "Read") (EApp (EVar "encodeUtf8") (ELit (LString "waiting"))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "ReadResult")))))) (ETuple (EApp (EMethodRef "debug") (EVar "exited")) (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cut")) (EApp (EMethodRef "debug") (EVar "kept"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTest false "a write begun by a cancelled task sends nothing though the pipe has room" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "lost")))) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoLet false false (PVar "cutEmpty") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoLet false false (PVar "sent") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "kept")))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EVar "None") (EVar "None")) (ELit (LString "Ok (Written 4)")) (ELit (LString "Ok ()")) (EApp (EVar "Ok") (ELit (LString "Drained kept"))) (ELit (LString "Ok (ChildExited (Exited 0))")))) (ETuple (ETuple (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cut")) (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cutEmpty"))) (EApp (EMethodRef "debug") (EVar "sent")) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "echoed"))) (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTypeSig false "cutWrite" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "cutWrite" ((PVar "owner") (PVar "p") (PVar "deadline") (PTuple (PVar "cut") (PVar "wait"))) (ELet false (PVar "tag") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "cut")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "wait")))) (ELit (LString "]"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (EVar "tag"))) (EVar "deadline")) (EVar "CancelToken.never")))))) (ELam ((PVar "answer")) (EApp (EMethodRef "deferPure") (EMatch (EVar "answer") (arm (PCon "Some" (PCon "Ok" (PCon "Written" PWild))) () (EApp (EVar "Some") (EVar "tag"))) (arm PWild () (EVar "None"))))))))))))
(DTypeSig false "cutWrites" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "cutWrites" ((PVar "owner") (PVar "p") (PVar "deadline") (PVar "turns")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EApp (EMethodRef "deferPure") (EVar "seen"))) (clause ((PCons (PVar "at") (PVar "rest")) (PVar "seen")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "cutWrite") (EVar "owner")) (EVar "p")) (EVar "deadline")) (EVar "at"))) (ELam ((PVar "tag")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "tag") (EVar "seen")))))))) (EApp (EApp (EVar "go") (EVar "turns")) (EListLit))))
(DTest false "a pipe write cut at any turn has reached the child exactly when it answered that it finished" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "wait")) (ETuple (EVar "cut") (EVar "wait")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 12)) true))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "cutWrites") (EVar "owner")) (EVar "p")) (EVar "deadline")) (EVar "turns")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Ok") (EBinOp "++" (ELit (LString "Drained ")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "tag")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "tag")) (EVar "acc")))) (ELit (LString ""))) (EVar "seen")))) (EVar "True") (EVar "True") (ELit (LString "Ok ()")) (ELit (LString "Ok (ChildExited (Exited 0))")))) (ETuple (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "echoed"))) (EApp (EApp (EDictApp "any") (EVar "isSome")) (EVar "seen")) (EApp (EApp (EDictApp "any") (EVar "isNone")) (EVar "seen")) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTypeSig false "holdSince" (TyFun (TyCon "Instant") (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Unit")))))
(DFunDef false "holdSince" ((PVar "t0") (PVar "ms")) (ELetGroup ((lgb "go" (clause (PWild) (EIf (EBinOp ">=" (EApp (EVar "toMillis") (EApp (EVar "Instant.elapsed") (EVar "t0"))) (EVar "ms")) (ELit LUnit) (EApp (EVar "go") (ELit LUnit)))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "held" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyEffect ("Clock") None (TyCon "Bool"))))
(DFunDef false "held" ((PVar "done")) (EBlock (DoExpr (EApp (EApp (EVar "holdSince") (EApp (EVar "Instant.now") (ELit LUnit))) (ELit (LInt 3)))) (DoExpr (EUnOp "!" (EVar "done")))))
(DTypeSig false "pacer" (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))
(DFunDef false "pacer" ((PVar "done")) (ELetGroup ((lgb "go" (clause () (EAnnot (ELam ((PVar "left")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "held") (EVar "done"))))) (ELam ((PVar "over")) (EIf (EBinOp "||" (EVar "over") (EBinOp "<=" (EVar "left") (ELit (LInt 0)))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))))))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock") (Some "e"))) (TyCon "Unit"))))))) (EApp (EVar "go") (ELit (LInt 200)))))
(DTypeSig false "spinning" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "spinning" ((PVar "rounds")) (EIf (EBinOp "<=" (EVar "rounds") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "spinning") (EBinOp "-" (EVar "rounds") (ELit (LInt 1))))))))
(DTypeSig false "tokenWrite" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "tokenWrite" ((PVar "owner") (PVar "p") (PVar "message") (PTuple (PVar "cut") (PVar "wait") (PVar "start"))) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "None"))))) (ELam ((PVar "got")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "CancelToken.new") (ELit LUnit))) (ELam ((PVar "token")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "cut"))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EVar "scope") (ELam ((PVar "inner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "inner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (EVar "start"))) (ELam (PWild) (EApp (EApp (EVar "finally") (EApp (EVar "spinning") (ELit (LInt 400)))) (EApp (EVar "CancelToken.cancel") (EVar "token"))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "idle") (EVar "wait"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (EVar "message"))) (EVar "Deadline.never")) (EVar "token"))) (ELam ((PVar "answer")) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "got")) (EApp (EVar "Some") (EApp (EMethodRef "debug") (EVar "answer")))))))))))))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EUnOp "!" (EVar "got")))))))))))))))
(DTypeSig false "tokenWrites" (TyFun (TyCon "Scope") (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "tokenWrites" ((PVar "owner") (PVar "p") (PVar "tagged") (PVar "turns")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EApp (EMethodRef "deferPure") (EVar "seen"))) (clause ((PCons (PVar "at") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "message") (EIf (EVar "tagged") (EApp (EMethodRef "debug") (EVar "at")) (ELit (LString "")))) (DoExpr (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "tokenWrite") (EVar "owner")) (EVar "p")) (EVar "message")) (EVar "at"))) (ELam ((PVar "answer")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (ETuple (EVar "message") (EVar "answer")) (EVar "seen")))))))))) (EApp (EApp (EVar "go") (EVar "turns")) (EListLit))))
(DTest false "a pipe write cancelled with the task that cancels its token does not answer that it was cancelled" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EApp (EVar "pipedOptions") (EListLit))) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "turns") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cut")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "wait")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "start")) (ETuple (EVar "cut") (EVar "wait") (EVar "start")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 5)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 20)) true))) (DoLet false false (PVar "seen") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "tokenWrites") (EVar "owner")) (EVar "p")) (EVar "True")) (EVar "turns")))))) (DoLet false false (PVar "empty") (EApp (EVar "run") (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EApp (EApp (EVar "tokenWrites") (EVar "owner")) (EVar "p")) (EVar "False")) (EVar "turns")))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "echoed") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "answers") (EApp (EApp (EMethodRef "filterMap") (EVar "snd")) (EBinOp "++" (EVar "seen") (EMethodRef "empty")))) (DoLet false false (PVar "sent") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EVar "isSome") (EVar "answer")))) (EVar "seen"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EApp (EVar "Ok") (EBinOp "++" (ELit (LString "Drained ")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "message") PWild)) (EBinOp "++" (EVar "message") (EVar "acc")))) (ELit (LString ""))) (EVar "sent")))) (ETuple (EVar "True") (EVar "True") (EVar "True")) (ELit (LString "Ok ()")) (ELit (LString "Ok (ChildExited (Exited 0))")))) (ETuple (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "a")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "Ok (Written "))) (EVar "a"))))) (EVar "answers"))) (EApp (EVar "drainedText") (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "echoed"))) (ETuple (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "sent"))) (EBinOp "<" (EApp (EMethodRef "length") (EVar "sent")) (EApp (EMethodRef "length") (EVar "seen"))) (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "answer"))) (EApp (EVar "isSome") (EVar "answer")))) (EMethodRef "empty"))) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTypeSig false "pacedWriteCut" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Deadline") (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyCon "Bool")))))
(DFunDef false "pacedWriteCut" ((PVar "p") (PVar "deadline")) (EApp (EVar "scope") (ELam ((PVar "owner")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1048576))) (ELit (LString "x"))))) (EVar "deadline")) (EVar "CancelToken.never"))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "Ref") (EVar "False"))))) (ELam ((PVar "done")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "newEvent") (ELit LUnit))))) (ELam ((PVar "stop")) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EVar "pacer") (EVar "done")))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "Scope.spawn") (EVar "owner")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "idle") (ELit (LInt 4)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "setEventInPlace") (EVar "stop")))))))) (ELam (PWild) (EApp (EApp (EVar "$core.deferThen") (EApp (EApp (EVar "until") (EApp (EVar "waitEvent") (EVar "stop"))) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 4194304))) (ELit (LString "x"))))) (EVar "deadline")) (EVar "CancelToken.never")))) (ELam ((PVar "answer")) (EApp (EApp (EVar "$core.deferThen") (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "done")) (EVar "True"))))) (ELam (PWild) (EApp (EMethodRef "deferPure") (EApp (EVar "isSome") (EVar "answer"))))))))))))))))))))
(DTest false "a pipe write sends no further chunk once its task is cancelled, though the pipe takes every chunk at once" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "wc -c"))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "answered") (EApp (EVar "run") (EApp (EApp (EVar "pacedWriteCut") (EVar "p")) (EVar "deadline")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "counted") (EApp (EVar "run") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoLet false false (PVar "arrived") (EMatch (EVar "counted") (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "decodeUtf8") (EVar "b"))) (ELam ((PVar "s")) (EApp (EVar "Int.parse") (EApp (EVar "trim") (EVar "s"))))))) (arm PWild () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EListLit) (ELit (LString "Ok ()")) (ELit (LString "Ok (ChildExited (Exited 0))")))) (ETuple (EVar "answered") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 1048576))) (EBinOp ">" (EVar "n") (ELit (LInt 2097152)))))) (EListLit (EVar "arrived"))) (EApp (EMethodRef "debug") (EVar "closed")) (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTest false "a wait begun by a cancelled task does not collect a child that has exited" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "run") (EApp (EVar "Deadline.after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString "exit 3"))))))) (DoExpr (EMatch (EApp (EVar "run") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "watched") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoExpr (EApp (EVar "run") (EApp (EVar "awaitAny") (EApp (EVar "exitWaits") (EVar "p"))))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoLet false false (PVar "uncollected") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "exited") (EApp (EVar "run") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "CancelToken.never")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EVar "None") (ELit (LInt 1)) (ELit (LString "Ok (ChildExited (Exited 3))")))) (ETuple (EVar "watched") (EApp (EApp (EMethodRef "map") (EMethodRef "debug")) (EVar "cut")) (EVar "uncollected") (EApp (EMethodRef "debug") (EVar "exited"))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "the child did not start"))))))))
(DTypeSig false "startCancelled" (TyFun (TyCon "String") (TyFun (TyCon "Deadline") (TyEffect ("Clock" "Exec" "FileRead") None (TyTuple (TyCon "Bool") (TyCon "Bool"))))))
(DFunDef false "startCancelled" ((PVar "marker") (PVar "deadline")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "arguments" (EListLit (ELit (LString "-c")) (ELit (LString ": > \"$1\"")) (ELit (LString "sh")) (EVar "marker")))))) (DoLet false false (PVar "cut") (EApp (EVar "run") (EApp (EVar "cancelledBefore") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "CancelToken.never"))))) (DoExpr (EApp (EVar "run") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 300)))))) (DoExpr (ETuple (EApp (EVar "isSome") (EVar "cut")) (EApp (EVar "fileExists") (EVar "marker"))))))
(DTest false "a start begun by a cancelled task answers nothing and starts no child" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (EVar "False") (EVar "False")) (ETuple (EVar "False") (EVar "False"))))) (EApp (EApp (EVar "withTempDir") (ELit (LString "medaka-process-async-before"))) (ELam ((PVar "dir")) (EListLit (EApp (EApp (EVar "startCancelled") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/expired")))) (EApp (EVar "deadlineIn") (ELit (LInt -1)))) (EApp (EApp (EVar "startCancelled") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/live")))) (EApp (EVar "deadlineIn") (EVar "boundMs"))))))))
