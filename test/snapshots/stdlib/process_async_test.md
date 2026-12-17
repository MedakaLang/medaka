# META
source_lines=681
stages=DESUGAR,MARK
# SOURCE
import async.{
  Async, runAsync, sleep, expiredNow, spawn, liftIO, yield, concurrent,
  spawnTask, await
}
import list.{replicate}
import process.{
  SpawnOptions(..), PipeChoice(..), GroupChoice(..), ExitStatus(..),
  OutputStream(..), ProcessError(..), closeStdin, dispose, submit, abortStart,
  LaunchProgress(..), StartError(..), ProcessSignal(..), signal
}
import process_async.{
  newCancelToken, cancel, cancelled, after, deadlineWait, startUntil, waitUntil,
  CancelToken, Deadline, WaitResult(..), readUntil, ReadResult(..), writeUntil,
  WriteResult(..), StartResult(..), LaunchStop(..), terminateUntil,
  StopResult(..), exitWaits, drainUntil, DrainResult(..)
}
import bytes.{encodeUtf8, decodeUtf8}
import bytes as B
import string.{repeat, trim}
import time.{millis, monotonic}
import test.{expectEqual, expectTrue, fail, labelFail}

options : SpawnOptions
options = SpawnOptions {
  argv = [],
  cwd = "/tmp",
  env = [],
  stdin = Null,
  stdout = Null,
  stderr = Null,
  group = SameGroup,
}

pipedOptions : List String -> SpawnOptions
pipedOptions args = { options | argv = args, stdin = Piped, stdout = Piped }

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
  let token = newCancelToken ()
  let before = cancelled token
  cancel token
  expectEqual (False, True) (before, cancelled token)

test "cancel takes priority over an expired deadline" =
  let deadline = runAsync (after (millis -1))
  let token = newCancelToken ()
  cancel token
  let result = runAsync (startUntil "/bin/true" options deadline token)
  expectTrue (match result
    Ok (StartCancelled LaunchStopped) => True
    _ => False)

test "expired deadline stops before submission" =
  let deadline = runAsync (after (millis -1))
  let result =
    runAsync (startUntil "/bin/true" options deadline (newCancelToken ()))
  expectTrue (match result
    Ok (StartTimedOut LaunchStopped) => True
    _ => False)

test "deadline wait remains absolute after delayed scheduling" =
  let deadline = runAsync (after (millis 5))
  runAsync (sleep (millis 20))
  expectTrue (expiredNow (deadlineWait deadline))

test "launch transfers an owner and observes direct child exit" =
  let deadline = runAsync (after (millis 5000))
  let outcome =
    runAsync (startUntil "/bin/true" options deadline (newCancelToken ()))
  let result = match outcome
    Ok (Started p) =>
      let exited = runAsync (waitUntil p deadline (newCancelToken ()))
      let disposed = dispose p
      match (exited, disposed)
        (Ok (ChildExited (Exited 0)), Ok _) => True
        _ => False
    _ => False
  expectTrue result

-- Starts `/bin/true` and waits for it: whether it ran and exited with 0.
startAndWait : Deadline <Clock, Exec "/bin/true" | e> ->
  Async <Clock, Exec "/bin/true" | e> Bool
startAndWait deadline = deferThen (startUntil
  "/bin/true"
  options
  deadline
  (newCancelToken ())) (outcome => match outcome
  Ok (Started p) => deferThen (waitUntil
    p
    deadline
    (newCancelToken ())) (exited => liftIO (_ => match (exited, dispose p)
    (Ok (ChildExited (Exited 0)), Ok _) => True
    _ => False))
  _ => deferPure False)

test "more tasks than the launch queue holds all start their program" =
  let deadline = runAsync (after (millis 20000))
  let ran = runAsync (concurrent (replicate 24 (startAndWait deadline)))
  expectEqual 24 (count identity ran)

test "a wait watches the child's exit while it runs, and nothing of a collected child" =
  let deadline = runAsync (after (millis 5000))
  let outcome =
    runAsync
      (startUntil
        "/bin/sh"
        (pipedOptions ["-c", "read line"])
        deadline
        (newCancelToken ()))
  let result = match outcome
    Ok (Started p) =>
      let running = length (exitWaits p)
      let closed = closeStdin p
      let exited = runAsync (waitUntil p deadline (newCancelToken ()))
      let collected = length (exitWaits p)
      let disposed = dispose p
      match (running, closed, exited, collected, disposed)
        (1, Ok _, Ok (ChildExited (Exited _)), 0, Ok _) => True
        _ => False
    _ => False
  expectTrue result

test "writes and reads child pipes with exact bytes" =
  let opts = pipedOptions []
  let deadline = runAsync (after (millis 5000))
  let started =
    runAsync (startUntil "/bin/cat" opts deadline (newCancelToken ()))
  let result = match started
    Ok (Started p) =>
      let empty =
        runAsync (writeUntil p (encodeUtf8 "") deadline (newCancelToken ()))
      let written =
        runAsync
          (writeUntil p (encodeUtf8 "hello") deadline (newCancelToken ()))
      let closed = closeStdin p
      let read =
        runAsync (readUntil p ChildStdout 100 deadline (newCancelToken ()))
      let exited = runAsync (waitUntil p deadline (newCancelToken ()))
      let disposed = dispose p
      match (empty, written, closed, read, exited, disposed)
        (Ok (Written 0), Ok (Written 5), Ok _, Ok (Read bytes), Ok (ChildExited (Exited 0)), Ok _) =>
          decodeUtf8 bytes == Some "hello"
        _ => False
    _ => False
  expectTrue result

test "cancellation wakes a parked read" =
  let opts = pipedOptions []
  let deadline = runAsync (after (millis 5000))
  let started =
    runAsync (startUntil "/bin/cat" opts deadline (newCancelToken ()))
  let result = match started
    Ok (Started p) =>
      let token = newCancelToken ()
      let reading = deferThen (spawn
        (deferThen (sleep (millis 20)) (_ => liftIO (_ => cancel token)))) (_ =>
        readUntil p ChildStdout 100 deadline token)
      let read = runAsync reading
      let closed = closeStdin p
      let exited = runAsync (waitUntil p deadline (newCancelToken ()))
      let disposed = dispose p
      match (read, closed, exited, disposed)
        (Ok ReadCancelled, Ok _, Ok (ChildExited (Exited 0)), Ok _) => True
        _ => False
    _ => False
  expectTrue result

test "backpressured write returns its committed prefix on timeout" =
  let opts = pipedOptions ["-c", "sleep 0.3; wc -c"]
  let launchDeadline = runAsync (after (millis 5000))
  let started =
    runAsync (startUntil "/bin/sh" opts launchDeadline (newCancelToken ()))
  let result = match started
    Ok (Started p) =>
      let bytes = encodeUtf8 (repeat 1000000 "x")
      let deadline = runAsync (after (millis 100))
      let written = runAsync (writeUntil p bytes deadline (newCancelToken ()))
      let closed = closeStdin p
      let observed =
        runAsync
          (readUntil p ChildStdout 100 launchDeadline (newCancelToken ()))
      let exited = runAsync (waitUntil p launchDeadline (newCancelToken ()))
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
  let deadline = runAsync (after (millis 5000))
  let started =
    runAsync (startUntil "/bin/sh" opts deadline (newCancelToken ()))
  let result = match started
    Ok (Started p) =>
      let token = newCancelToken ()
      let bytes = encodeUtf8 (repeat 1000000 "x")
      let writing = deferThen (spawn
        (deferThen (sleep (millis 100)) (_ => liftIO (_ =>
          cancel token)))) (_ =>
        writeUntil p bytes deadline token)
      let written = runAsync writing
      let closed = closeStdin p
      let observed =
        runAsync (readUntil p ChildStdout 100 deadline (newCancelToken ()))
      let exited = runAsync (waitUntil p deadline (newCancelToken ()))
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
    argv = ["-c", "cat >/dev/null"],
    cwd = "/tmp",
    env = [],
    stdin = Piped,
    stdout = Null,
    stderr = Null,
    group = SameGroup,
  }
  let deadline = runAsync (after (millis 5000))
  let started =
    runAsync (startUntil "/bin/sh" opts deadline (newCancelToken ()))
  let result = match started
    Ok (Started p) =>
      let token = newCancelToken ()
      let bytes = encodeUtf8 (repeat 10000000 "x")
      let cancelTask =
        deferThen (yieldSteps 30) (_ => liftIO (_ => cancel token))
      let writing =
        deferThen (spawn cancelTask) (_ => writeUntil p bytes deadline token)
      let written = runAsync writing
      let closed = closeStdin p
      let exited = runAsync (waitUntil p deadline (newCancelToken ()))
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
  Deadline <Clock, Exec p | e> ->
  <Clock, Exec p | e> Bool
cleanupStart (Ok (Started p)) deadline =
  let closed = closeStdin p
  let exited = runAsync (waitUntil p deadline (newCancelToken ()))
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
  let deadline = runAsync (after (millis 5000))
  let started =
    runAsync (startUntil "/bin/true" options deadline (newCancelToken ()))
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
  let deadline = runAsync (after (millis 5000))
  let first =
    runAsync (startUntil "/bin/sh" stalled deadline (newCancelToken ()))
  let second =
    runAsync (startUntil "/bin/cat" echo deadline (newCancelToken ()))
  let result = match (first, second)
    (Ok (Started a), Ok (Started b)) =>
      let token = newCancelToken ()
      let progress = Ref False
      let status = Ref False
      let offset = Ref 0
      let writing = deferThen (writeUntil
        a
        (encodeUtf8 (repeat 1000000 "x"))
        deadline
        token) (outcome => liftIO (_ => match outcome
        Ok (WriteCancelled n) => offset := n
        _ => ()))
      let concurrent = deferThen (spawn writing) (_ => deferThen (spawn
        (deferThen (sleep (millis 20)) (_ => liftIO (_ =>
          status := True)))) (_ => deferThen (writeUntil
        b
        (encodeUtf8 "ready")
        deadline
        (newCancelToken ())) (sent => deferThen (readUntil
        b
        ChildStdout
        100
        deadline
        (newCancelToken ())) (received => deferThen (sleep
        (millis 100)) (_ => liftIO (_ =>
        progress :=
          !status
            && (match (sent, received)
              (Ok (Written 5), Ok (Read bytes)) =>
                decodeUtf8 bytes == Some "ready"
              _ => False)
        cancel token))))))
      runAsync concurrent
      let closedA = closeStdin a
      let closedB = closeStdin b
      let observed =
        runAsync (readUntil a ChildStdout 100 deadline (newCancelToken ()))
      let exitedA = runAsync (waitUntil a deadline (newCancelToken ()))
      let exitedB = runAsync (waitUntil b deadline (newCancelToken ()))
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
      let cleanupDeadline = runAsync (after (millis 5000))
      let _ = cleanupStart first cleanupDeadline
      let _ = cleanupStart second cleanupDeadline
      False
  expectTrue result

sleeper : SpawnOptions
sleeper = { options | argv = ["30"] }

-- The bound, in milliseconds, that every start and every cleanup wait ends at.
boundMs : Int
boundMs = 5000

deadlineIn : Int -> <Clock | e> Deadline <Clock | e>
deadlineIn ms = runAsync (after (millis ms))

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
    (runAsync (waitUntil p (deadlineIn boundMs) (newCancelToken ())))

-- The stop's answer, the milliseconds the stop took, and the dispose's answer,
-- each reported apart. Only the stop is timed.
stopAndDispose : Process p ->
  Int ->
  Deadline <Clock, Exec p | e> ->
  <Clock, Exec p | e> (Result ProcessError StopResult, Int, Result ProcessError Unit)
stopAndDispose p graceMs deadline =
  let t0 = monotonic ()
  let stopped = runAsync (terminateUntil p (millis graceMs) deadline)
  let ms = floatToInt ((monotonic () - t0) * 1000.0)
  reapAfterStop p stopped
  (stopped, ms, dispose p)

stopSleeper : Int -> <Clock, Exec "/bin/sleep"> Option StopResult
stopSleeper graceMs =
  let deadline = deadlineIn boundMs
  match runAsync (startUntil "/bin/sleep" sleeper deadline (newCancelToken ()))
    Ok (Started p) => match stopAndDispose p graceMs deadline
      (Ok result, _, Ok _) => Some result
      _ => None
    _ => None

test "terminate on a disposed handle is ProcessClosed" =
  let deadline = runAsync (after (millis 5000))
  match runAsync (startUntil "/bin/true" options deadline (newCancelToken ()))
    Ok (Started p) =>
      let exited = runAsync (waitUntil p deadline (newCancelToken ()))
      let disposed = dispose p
      let stopped = runAsync (terminateUntil p (millis 100) deadline)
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
  argv = ["-c", "trap '' TERM; echo ready; exec sleep 30"],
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
  match runAsync (startUntil "/bin/sh" stubborn start (newCancelToken ()))
    Ok (Started p) =>
      match runAsync (readUntil p ChildStdout 100 start (newCancelToken ()))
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
  let opts = { options | argv = ["-c", script], stdout = Piped }
  let deadline = runAsync (after (millis ms))
  match runAsync (startUntil "/bin/sh" opts deadline (newCancelToken ()))
    Ok (Started p) =>
      let token = newCancelToken ()
      let drained =
        runAsync
          (deferThen (spawn (prepare token)) (_ =>
            drainUntil p ChildStdout limit deadline token))
      let later = runAsync (after (millis 2000))
      bestEffort
        "the child is killed only to clean up"
        (runAsync (terminateUntil p (millis 0) later))
      bestEffort "the child is already collected" (dispose p)
      mapErr debug drained
    _ => Err "the child did not start"

test "a launch into a missing directory names it" =
  let deadline = runAsync (after (millis 5000))
  let opts = { options | cwd = "/medaka-no-such-dir" }
  expectEqual
    "could not start the program: entering its working directory failed (chdir /medaka-no-such-dir): no such file or directory"
    (match runAsync (startUntil "/bin/true" opts deadline (newCancelToken ()))
      Err e => display e
      Ok _ => "the launch did not fail")

test "a launch carries many arguments, many variables and a long argument" =
  let deadline = runAsync (after (millis 5000))
  let script = "[ $# -eq 301 ] && [ ${#1} -eq 100000 ] && [ \"$V299\" = y ]"
  let opts = { options |
    argv = ["-c", script, "sh", repeat 100000 "x"] ++ replicate 300 "a",
    env = map (i => ("V\{intToString i}", "y")) [0..300],
  }
  let result =
    match runAsync (startUntil "/bin/sh" opts deadline (newCancelToken ()))
      Ok (Started p) =>
        let exited = runAsync (waitUntil p deadline (newCancelToken ()))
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
            deferThen (sleep (millis 200)) (_ => liftIO (_ => cancel token)))),
    ]

-- The pattern `drainUntil`'s documentation gives: each stream drained in a
-- task of its own while the child is waited for.  The child writes more than
-- a pipe holds to both, so it finishes only if both are read at once.
test "draining both streams in tasks of their own collects a child that fills both" =
  let opts = { options |
    argv = ["-c", "head -c 200000 /dev/zero; head -c 150000 /dev/zero >&2"],
    stdout = Piped,
    stderr = Piped,
  }
  let deadline = runAsync (after (millis 10000))
  let token = newCancelToken ()
  let collected = match runAsync (startUntil "/bin/sh" opts deadline token)
    Ok (Started p) =>
      let run = deferThen (spawnTask
        (drainUntil
          p
          ChildStdout
          None
          deadline
          token)) (outTask => deferThen (spawnTask
        (drainUntil
          p
          ChildStderr
          None
          deadline
          token)) (errTask => deferThen (waitUntil
        p
        deadline
        token) (ended => deferThen (await outTask) (out => deferThen (await
        errTask) (err => deferPure (ended, out, err))))))
      let answer = runAsync run
      bestEffort "the child is already collected" (dispose p)
      match answer
        (Ok (ChildExited (Exited 0)), Ok (Drained out), Ok (Drained err)) =>
          Ok (B.length out, B.length err)
        other => Err (debug other)
    _ => Err "the child did not start"
  expectEqual (Ok (200000, 150000)) collected
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "runAsync" false) (mem "sleep" false) (mem "expiredNow" false) (mem "spawn" false) (mem "liftIO" false) (mem "yield" false) (mem "concurrent" false) (mem "spawnTask" false) (mem "await" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("process") ((mem "SpawnOptions" true) (mem "PipeChoice" true) (mem "GroupChoice" true) (mem "ExitStatus" true) (mem "OutputStream" true) (mem "ProcessError" true) (mem "closeStdin" false) (mem "dispose" false) (mem "submit" false) (mem "abortStart" false) (mem "LaunchProgress" true) (mem "StartError" true) (mem "ProcessSignal" true) (mem "signal" false))))
(DUse false (UseGroup ("process_async") ((mem "newCancelToken" false) (mem "cancel" false) (mem "cancelled" false) (mem "after" false) (mem "deadlineWait" false) (mem "startUntil" false) (mem "waitUntil" false) (mem "CancelToken" false) (mem "Deadline" false) (mem "WaitResult" true) (mem "readUntil" false) (mem "ReadResult" true) (mem "writeUntil" false) (mem "WriteResult" true) (mem "StartResult" true) (mem "LaunchStop" true) (mem "terminateUntil" false) (mem "StopResult" true) (mem "exitWaits" false) (mem "drainUntil" false) (mem "DrainResult" true))))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false) (mem "decodeUtf8" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "repeat" false) (mem "trim" false))))
(DUse false (UseGroup ("time") ((mem "millis" false) (mem "monotonic" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectTrue" false) (mem "fail" false) (mem "labelFail" false))))
(DTypeSig false "options" (TyCon "SpawnOptions"))
(DFunDef false "options" () (ERecordCreate "SpawnOptions" ((fa "argv" (EListLit)) (fa "cwd" (ELit (LString "/tmp"))) (fa "env" (EListLit)) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "pipedOptions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SpawnOptions")))
(DFunDef false "pipedOptions" ((PVar "args")) (ERecordUpdate (EVar "options") ((fa "argv" (EVar "args")) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Piped")))))
(DTest false "how a read, a write, a wait and a stop ended can be compared and printed" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LString "ReadTimedOut")) (ELit (LString "WriteTimedOut 2")) (ELit (LString "ChildExited (Exited 3)")) (ELit (LString "Killed (Signalled 9 False)"))))) (ETuple (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0)))) (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0))))) (EBinOp "/=" (EApp (EVar "Written") (ELit (LInt 4))) (EApp (EVar "WriteTimedOut") (ELit (LInt 4))))) (EBinOp "/=" (EVar "ReadCancelled") (EVar "EndOfStream"))) (EBinOp "/=" (EApp (EVar "Stopped") (EApp (EVar "Exited") (ELit (LInt 0)))) (EVar "KillTimedOut"))) (EListLit (EApp (EVar "debug") (EVar "ReadTimedOut")) (EApp (EVar "debug") (EApp (EVar "WriteTimedOut") (ELit (LInt 2)))) (EApp (EVar "debug") (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 3))))) (EApp (EVar "debug") (EApp (EVar "Killed") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False"))))))))
(DTest false "cancel tokens retain cancellation" (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "before") (EApp (EVar "cancelled") (EVar "token"))) (DoExpr (EApp (EVar "cancel") (EVar "token"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True"))) (ETuple (EVar "before") (EApp (EVar "cancelled") (EVar "token")))))))
(DTest false "cancel takes priority over an expired deadline" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoExpr (EApp (EVar "cancel") (EVar "token"))) (DoLet false false (PVar "result") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "token")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Ok" (PCon "StartCancelled" (PCon "LaunchStopped"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "expired deadline stops before submission" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "result") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoExpr (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchStopped"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "deadline wait remains absolute after delayed scheduling" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoExpr (EApp (EVar "runAsync") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "expiredNow") (EApp (EVar "deadlineWait") (EVar "deadline")))))))
(DTest false "launch transfers an owner and observes direct child exit" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "outcome") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "startAndWait" (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" (atom "Exec" "/bin/true")) (Some "e"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/true")) (Some "e"))) (TyCon "Bool"))))
(DFunDef false "startAndWait" ((PVar "deadline")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (ELam ((PVar "outcome")) (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (ELam ((PVar "exited")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (ETuple (EVar "exited") (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (arm PWild () (EApp (EVar "deferPure") (EVar "False")))))))
(DTest false "more tasks than the launch queue holds all start their program" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 20000)))))) (DoLet false false (PVar "ran") (EApp (EVar "runAsync") (EApp (EVar "concurrent") (EApp (EApp (EVar "replicate") (ELit (LInt 24))) (EApp (EVar "startAndWait") (EVar "deadline")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 24))) (EApp (EApp (EVar "count") (EVar "identity")) (EVar "ran"))))))
(DTest false "a wait watches the child's exit while it runs, and nothing of a collected child" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "outcome") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "read line"))))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "running") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "collected") (EApp (EVar "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "running") (EVar "closed") (EVar "exited") (EVar "collected") (EVar "disposed")) (arm (PTuple (PLit (LInt 1)) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" PWild))) (PLit (LInt 0)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "writes and reads child pipes with exact bytes" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "empty") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "written") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "hello")))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "read") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "empty") (EVar "written") (EVar "closed") (EVar "read") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "Written" (PLit (LInt 0)))) (PCon "Ok" (PCon "Written" (PLit (LInt 5)))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "bytes"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "hello"))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "cancellation wakes a parked read" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "reading") (EApp (EApp (EVar "deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "cancel") (EVar "token")))))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "token"))))) (DoLet false false (PVar "read") (EApp (EVar "runAsync") (EVar "reading"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "read") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "ReadCancelled")) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "backpressured write returns its committed prefix on timeout" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "launchDeadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "launchDeadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 100)))))) (DoLet false false (PVar "written") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "launchDeadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "launchDeadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteTimedOut" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "backpressured cancellation retains its committed prefix" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "writing") (EApp (EApp (EVar "deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "cancel") (EVar "token")))))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))) (DoLet false false (PVar "written") (EApp (EVar "runAsync") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "yieldSteps" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldSteps" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (ELit LUnit)) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldSteps") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTest false "continuous writable progress yields to cancellation" (EBlock (DoLet false false (PVar "opts") (ERecordCreate "SpawnOptions" ((fa "argv" (EListLit (ELit (LString "-c")) (ELit (LString "cat >/dev/null")))) (fa "cwd" (ELit (LString "/tmp"))) (fa "env" (EListLit)) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 10000000))) (ELit (LString "x"))))) (DoLet false false (PVar "cancelTask") (EApp (EApp (EVar "deferThen") (EApp (EVar "yieldSteps") (ELit (LInt 30)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "cancel") (EVar "token"))))))) (DoLet false false (PVar "writing") (EApp (EApp (EVar "deferThen") (EApp (EVar "spawn") (EVar "cancelTask"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))) (DoLet false false (PVar "written") (EApp (EVar "runAsync") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 10000000))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "drainLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Bool")))))
(DFunDef false "drainLaunch" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "drainLaunch" ((PVar "ticket") (PVar "n")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchFailed" PWild)) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchPending")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "cleanupStart" (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyCon "Bool")))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "Started" (PVar "p"))) (PVar "deadline")) (EBlock (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" PWild)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchCleanupPending" (PVar "ticket") PWild))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartCancelled" (PCon "LaunchCleanupPending" (PVar "ticket") PWild))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartCleanupPending" PWild (PVar "ticket"))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchStopped"))) PWild) (EVar "True"))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartCancelled" (PCon "LaunchStopped"))) PWild) (EVar "True"))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartRejected" PWild)) PWild) (EVar "True"))
(DFunDef false "cleanupStart" (PWild PWild) (EVar "False"))
(DTest false "partial launch outcomes release their owners" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "cleanedStarted") (EApp (EApp (EVar "cleanupStart") (EVar "started")) (EVar "deadline"))) (DoLet false false (PVar "timed") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "cancelled") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartCancelled") (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "rejected") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "ProcessBusy")) (EVar "ticket")))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "stopped") (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EVar "LaunchStopped")))) (EVar "deadline"))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "ProcessBusy")))) (EVar "deadline"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "True") (EVar "True") (EVar "True") (EVar "True") (EVar "True"))) (EListLit (EVar "cleanedStarted") (EVar "timed") (EVar "cancelled") (EVar "rejected") (EVar "stopped") (EVar "refused"))))))
(DTest false "a backpressured worker does not prevent another worker or status progress" (EBlock (DoLet false false (PVar "stalled") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "echo") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "first") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stalled")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "second") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "echo")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (ETuple (EVar "first") (EVar "second")) (arm (PTuple (PCon "Ok" (PCon "Started" (PVar "a"))) (PCon "Ok" (PCon "Started" (PVar "b")))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "progress") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "status") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "offset") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "writing") (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "a")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "outcome")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) () (EApp (EApp (EVar "$setRef") (EVar "offset")) (EVar "n"))) (arm PWild () (ELit LUnit)))))))) (DoLet false false (PVar "concurrent") (EApp (EApp (EVar "deferThen") (EApp (EVar "spawn") (EVar "writing"))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EVar "spawn") (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "status")) (EVar "True")))))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "b")) (EApp (EVar "encodeUtf8") (ELit (LString "ready")))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (ELam ((PVar "sent")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "b")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (ELam ((PVar "received")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "progress")) (EBinOp "&&" (EUnOp "!" (EVar "status")) (EMatch (ETuple (EVar "sent") (EVar "received")) (arm (PTuple (PCon "Ok" (PCon "Written" (PLit (LInt 5)))) (PCon "Ok" (PCon "Read" (PVar "bytes")))) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "ready"))))) (arm PWild () (EVar "False")))))) (DoExpr (EApp (EVar "cancel") (EVar "token"))))))))))))))))) (DoExpr (EApp (EVar "runAsync") (EVar "concurrent"))) (DoLet false false (PVar "closedA") (EApp (EVar "closeStdin") (EVar "a"))) (DoLet false false (PVar "closedB") (EApp (EVar "closeStdin") (EVar "b"))) (DoLet false false (PVar "observed") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "a")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exitedA") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "a")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exitedB") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "b")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposedA") (EApp (EVar "dispose") (EVar "a"))) (DoLet false false (PVar "disposedB") (EApp (EVar "dispose") (EVar "b"))) (DoExpr (EMatch (ETuple (EVar "observed") (EVar "exitedA") (EVar "exitedB") (EVar "disposedA") (EVar "disposedB") (EVar "closedA") (EVar "closedB")) (arm (PTuple (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EUnOp "!" (EVar "progress")) (EUnOp "!" (EVar "status"))) (EBinOp ">" (EUnOp "!" (EVar "offset")) (ELit (LInt 0)))) (EBinOp "<" (EUnOp "!" (EVar "offset")) (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EVar "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EUnOp "!" (EVar "offset"))))))) (arm PWild () (EVar "False")))))) (arm PWild () (EBlock (DoLet false false (PVar "cleanupDeadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false PWild (EApp (EApp (EVar "cleanupStart") (EVar "first")) (EVar "cleanupDeadline"))) (DoLet false false PWild (EApp (EApp (EVar "cleanupStart") (EVar "second")) (EVar "cleanupDeadline"))) (DoExpr (EVar "False")))))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "sleeper" (TyCon "SpawnOptions"))
(DFunDef false "sleeper" () (ERecordUpdate (EVar "options") ((fa "argv" (EListLit (ELit (LString "30")))))))
(DTypeSig false "boundMs" (TyCon "Int"))
(DFunDef false "boundMs" () (ELit (LInt 5000)))
(DTypeSig false "deadlineIn" (TyFun (TyCon "Int") (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Deadline") (TyRow ("Clock") (Some "e"))))))
(DFunDef false "deadlineIn" ((PVar "ms")) (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (EVar "ms")))))
(DTypeSig false "reapAfterStop" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Unit")))))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Stopped" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Killed" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" ((PVar "p") PWild) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child may already be gone"))) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Kill")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the wait only reaps; dispose reports whether the child ended"))) (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (EApp (EVar "newCancelToken") (ELit LUnit))))))))
(DTypeSig false "stopAndDispose" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit"))))))))
(DFunDef false "stopAndDispose" ((PVar "p") (PVar "graceMs") (PVar "deadline")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonic") (ELit LUnit))) (DoLet false false (PVar "stopped") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (EVar "graceMs"))) (EVar "deadline")))) (DoLet false false (PVar "ms") (EApp (EVar "floatToInt") (EBinOp "*" (EBinOp "-" (EApp (EVar "monotonic") (ELit LUnit)) (EVar "t0")) (ELit (LFloat 1000.0))))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EVar "stopped"))) (DoExpr (ETuple (EVar "stopped") (EVar "ms") (EApp (EVar "dispose") (EVar "p"))))))
(DTypeSig false "stopSleeper" (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" "/bin/sleep")) None (TyApp (TyCon "Option") (TyCon "StopResult")))))
(DFunDef false "stopSleeper" ((PVar "graceMs")) (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sleep"))) (EVar "sleeper")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EVar "deadline")) (arm (PTuple (PCon "Ok" (PVar "result")) PWild (PCon "Ok" PWild)) () (EApp (EVar "Some") (EVar "result"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))))
(DTest false "terminate on a disposed handle is ProcessClosed" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoExpr (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoLet false false (PVar "stopped") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 100)))) (EVar "deadline")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "exited") (EVar "disposed") (EVar "stopped")) (arm (PTuple (PCon "Ok" (PCon "ChildExited" PWild)) (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "True")) (arm PWild () (EVar "False"))))))) (arm PWild () (EApp (EVar "expectTrue") (EVar "False")))))))
(DTest false "a child that honours Terminate within grace is Stopped" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 2000))) (arm (PCon "Some" (PCon "Stopped" (PCon "Signalled" PWild PWild))) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTest false "zero grace goes straight to Kill" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 0))) (arm (PCon "Some" (PCon "Killed" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "stubborn" (TyCon "SpawnOptions"))
(DFunDef false "stubborn" () (ERecordUpdate (EVar "options") ((fa "argv" (EListLit (ELit (LString "-c")) (ELit (LString "trap '' TERM; echo ready; exec sleep 30")))) (fa "stdout" (EVar "Piped")) (fa "group" (EVar "OwnGroup")))))
(DTypeSig false "stopStubborn" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "StopResult") (TyCon "Int"))))))
(DFunDef false "stopStubborn" ((PTuple (PVar "deadlineMs") (PVar "graceMs"))) (EBlock (DoLet false false (PVar "start") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (EVar "start")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "start")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Read" PWild)) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EApp (EVar "deadlineIn") (EVar "deadlineMs"))) (arm (PTuple (PCon "Ok" (PCon "KillTimedOut")) (PVar "ms") PWild) () (EApp (EVar "Ok") (ETuple (EVar "KillTimedOut") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ETuple (EVar "result") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Err" PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms, then dispose failed"))))) (arm (PTuple (PCon "Err" PWild) PWild PWild) () (EApp (EVar "Err") (ELit (LString "the stop answered an error")))))) (arm PWild () (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (ELit (LInt 0))) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple PWild PWild (PVar "disposed")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is being abandoned"))) (EVar "disposed"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child never reported ready within ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "boundMs")))) (ELit (LString " ms"))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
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
(DFunDef false "drainShell" ((PVar "script") (PVar "limit") (PVar "ms") (PVar "prepare")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "argv" (EListLit (ELit (LString "-c")) (EVar "script"))) (fa "stdout" (EVar "Piped"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (EVar "ms"))))) (DoExpr (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "drained") (EApp (EVar "runAsync") (EApp (EApp (EVar "deferThen") (EApp (EVar "spawn") (EApp (EVar "prepare") (EVar "token")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "limit")) (EVar "deadline")) (EVar "token")))))) (DoLet false false (PVar "later") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is killed only to clean up"))) (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "later"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "mapErr") (EVar "debug")) (EVar "drained"))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
(DTest false "a launch into a missing directory names it" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "cwd" (ELit (LString "/medaka-no-such-dir")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "could not start the program: entering its working directory failed (chdir /medaka-no-such-dir): no such file or directory"))) (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "display") (EVar "e"))) (arm (PCon "Ok" PWild) () (ELit (LString "the launch did not fail"))))))))
(DTest false "a launch carries many arguments, many variables and a long argument" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "script") (ELit (LString "[ $# -eq 301 ] && [ ${#1} -eq 100000 ] && [ \"$V299\" = y ]"))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "argv" (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "x")))) (EApp (EApp (EVar "replicate") (ELit (LInt 300))) (ELit (LString "a"))))) (fa "env" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "V")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))) (ELit (LString "y"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) false)))))) (DoLet false false (PVar "result") (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoExpr (EMatch (EApp (EVar "dispose") (EVar "p")) (arm (PCon "Ok" PWild) () (EApp (EVar "debug") (EVar "exited"))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "dispose failed: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "e")))) (ELit (LString "")))))))) (arm (PCon "Ok" PWild) () (ELit (LString "the launch ended without a child"))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "debug") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "WaitResult"))))) (EVar "result")))))
(DTypeSig false "drainedText" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DrainResult")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "drainedText" ((PVar "r")) (ELetGroup ((lgb "text" (clause ((PVar "b")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "identity")) (EApp (EVar "decodeUtf8") (EVar "b")))))) (EMatch (EVar "r") (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainLimited" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainTimedOut" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainTimedOut ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainCancelled" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainCancelled ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))))))
(DTest false "a drain reads a stream to its end" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "Drained hello world")))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))))))
(DTest false "a drain keeps exactly the limit, and says so only when the child wrote more" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "Drained hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited "))) (EApp (EVar "Ok") (ELit (LString "Drained "))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "true"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))))))
(DTest false "a drain of more than one read's worth answers every byte" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 200005)))) (EMatch (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "head -c 200005 /dev/zero"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EApp (EVar "B.length") (EVar "b")))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EVar "debug") (EVar "other")))))))
(DTest false "a drain stopped by its deadline or its token answers what it had read" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "DrainTimedOut ab"))) (EApp (EVar "Ok") (ELit (LString "DrainCancelled ab"))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 300))) (ELam (PWild) (EApp (EVar "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 5000))) (ELam ((PVar "token")) (EApp (EApp (EVar "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 200))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "cancel") (EVar "token"))))))))))))
(DTest false "draining both streams in tasks of their own collects a child that fills both" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "argv" (EListLit (ELit (LString "-c")) (ELit (LString "head -c 200000 /dev/zero; head -c 150000 /dev/zero >&2")))) (fa "stdout" (EVar "Piped")) (fa "stderr" (EVar "Piped"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 10000)))))) (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "collected") (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "token"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "run") (EApp (EApp (EVar "deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "token")))) (ELam ((PVar "outTask")) (EApp (EApp (EVar "deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStderr")) (EVar "None")) (EVar "deadline")) (EVar "token")))) (ELam ((PVar "errTask")) (EApp (EApp (EVar "deferThen") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "ended")) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "outTask"))) (ELam ((PVar "out")) (EApp (EApp (EVar "deferThen") (EApp (EVar "await") (EVar "errTask"))) (ELam ((PVar "err")) (EApp (EVar "deferPure") (ETuple (EVar "ended") (EVar "out") (EVar "err")))))))))))))) (DoLet false false (PVar "answer") (EApp (EVar "runAsync") (EVar "run"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "answer") (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" (PCon "Drained" (PVar "out"))) (PCon "Ok" (PCon "Drained" (PVar "err")))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "B.length") (EVar "out")) (EApp (EVar "B.length") (EVar "err"))))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EVar "debug") (EVar "other")))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 200000)) (ELit (LInt 150000))))) (EVar "collected")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "runAsync" false) (mem "sleep" false) (mem "expiredNow" false) (mem "spawn" false) (mem "liftIO" false) (mem "yield" false) (mem "concurrent" false) (mem "spawnTask" false) (mem "await" false))))
(DUse false (UseGroup ("list") ((mem "replicate" false))))
(DUse false (UseGroup ("process") ((mem "SpawnOptions" true) (mem "PipeChoice" true) (mem "GroupChoice" true) (mem "ExitStatus" true) (mem "OutputStream" true) (mem "ProcessError" true) (mem "closeStdin" false) (mem "dispose" false) (mem "submit" false) (mem "abortStart" false) (mem "LaunchProgress" true) (mem "StartError" true) (mem "ProcessSignal" true) (mem "signal" false))))
(DUse false (UseGroup ("process_async") ((mem "newCancelToken" false) (mem "cancel" false) (mem "cancelled" false) (mem "after" false) (mem "deadlineWait" false) (mem "startUntil" false) (mem "waitUntil" false) (mem "CancelToken" false) (mem "Deadline" false) (mem "WaitResult" true) (mem "readUntil" false) (mem "ReadResult" true) (mem "writeUntil" false) (mem "WriteResult" true) (mem "StartResult" true) (mem "LaunchStop" true) (mem "terminateUntil" false) (mem "StopResult" true) (mem "exitWaits" false) (mem "drainUntil" false) (mem "DrainResult" true))))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false) (mem "decodeUtf8" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("string") ((mem "repeat" false) (mem "trim" false))))
(DUse false (UseGroup ("time") ((mem "millis" false) (mem "monotonic" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectTrue" false) (mem "fail" false) (mem "labelFail" false))))
(DTypeSig false "options" (TyCon "SpawnOptions"))
(DFunDef false "options" () (ERecordCreate "SpawnOptions" ((fa "argv" (EListLit)) (fa "cwd" (ELit (LString "/tmp"))) (fa "env" (EListLit)) (fa "stdin" (EVar "Null")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup")))))
(DTypeSig false "pipedOptions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "SpawnOptions")))
(DFunDef false "pipedOptions" ((PVar "args")) (ERecordUpdate (EVar "options") ((fa "argv" (EVar "args")) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Piped")))))
(DTest false "how a read, a write, a wait and a stop ended can be compared and printed" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LString "ReadTimedOut")) (ELit (LString "WriteTimedOut 2")) (ELit (LString "ChildExited (Exited 3)")) (ELit (LString "Killed (Signalled 9 False)"))))) (ETuple (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0)))) (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0))))) (EBinOp "/=" (EApp (EVar "Written") (ELit (LInt 4))) (EApp (EVar "WriteTimedOut") (ELit (LInt 4))))) (EBinOp "/=" (EVar "ReadCancelled") (EVar "EndOfStream"))) (EBinOp "/=" (EApp (EVar "Stopped") (EApp (EVar "Exited") (ELit (LInt 0)))) (EVar "KillTimedOut"))) (EListLit (EApp (EMethodRef "debug") (EVar "ReadTimedOut")) (EApp (EMethodRef "debug") (EApp (EVar "WriteTimedOut") (ELit (LInt 2)))) (EApp (EMethodRef "debug") (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 3))))) (EApp (EMethodRef "debug") (EApp (EVar "Killed") (EApp (EApp (EVar "Signalled") (ELit (LInt 9))) (EVar "False"))))))))
(DTest false "cancel tokens retain cancellation" (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "before") (EApp (EVar "cancelled") (EVar "token"))) (DoExpr (EApp (EVar "cancel") (EVar "token"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True"))) (ETuple (EVar "before") (EApp (EVar "cancelled") (EVar "token")))))))
(DTest false "cancel takes priority over an expired deadline" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoExpr (EApp (EVar "cancel") (EVar "token"))) (DoLet false false (PVar "result") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EVar "token")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Ok" (PCon "StartCancelled" (PCon "LaunchStopped"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "expired deadline stops before submission" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt -1)))))) (DoLet false false (PVar "result") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoExpr (EApp (EVar "expectTrue") (EMatch (EVar "result") (arm (PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchStopped"))) () (EVar "True")) (arm PWild () (EVar "False")))))))
(DTest false "deadline wait remains absolute after delayed scheduling" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5)))))) (DoExpr (EApp (EVar "runAsync") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "expiredNow") (EApp (EVar "deadlineWait") (EVar "deadline")))))))
(DTest false "launch transfers an owner and observes direct child exit" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "outcome") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "startAndWait" (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" (atom "Exec" "/bin/true")) (Some "e"))) (TyApp (TyApp (TyCon "Async") (TyRow ("Clock" (atom "Exec" "/bin/true")) (Some "e"))) (TyCon "Bool"))))
(DFunDef false "startAndWait" ((PVar "deadline")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (ELam ((PVar "outcome")) (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (ELam ((PVar "exited")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (ETuple (EVar "exited") (EApp (EVar "dispose") (EVar "p"))) (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))))) (arm PWild () (EApp (EMethodRef "deferPure") (EVar "False")))))))
(DTest false "more tasks than the launch queue holds all start their program" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 20000)))))) (DoLet false false (PVar "ran") (EApp (EVar "runAsync") (EApp (EVar "concurrent") (EApp (EApp (EVar "replicate") (ELit (LInt 24))) (EApp (EVar "startAndWait") (EVar "deadline")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 24))) (EApp (EApp (EDictApp "count") (EVar "identity")) (EVar "ran"))))))
(DTest false "a wait watches the child's exit while it runs, and nothing of a collected child" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "outcome") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "read line"))))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "running") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "collected") (EApp (EMethodRef "length") (EApp (EVar "exitWaits") (EVar "p")))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "running") (EVar "closed") (EVar "exited") (EVar "collected") (EVar "disposed")) (arm (PTuple (PLit (LInt 1)) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" PWild))) (PLit (LInt 0)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "writes and reads child pipes with exact bytes" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "empty") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "")))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "written") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EApp (EVar "encodeUtf8") (ELit (LString "hello")))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "read") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EMethodRef "empty") (EVar "written") (EVar "closed") (EVar "read") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "Written" (PLit (LInt 0)))) (PCon "Ok" (PCon "Written" (PLit (LInt 5)))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "bytes"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "hello"))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "cancellation wakes a parked read" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "reading") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "cancel") (EVar "token")))))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EVar "token"))))) (DoLet false false (PVar "read") (EApp (EVar "runAsync") (EVar "reading"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "read") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "ReadCancelled")) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "backpressured write returns its committed prefix on timeout" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "launchDeadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "launchDeadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 100)))))) (DoLet false false (PVar "written") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "launchDeadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "launchDeadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteTimedOut" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EDictApp "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTest false "backpressured cancellation retains its committed prefix" (EBlock (DoLet false false (PVar "opts") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (DoLet false false (PVar "writing") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "cancel") (EVar "token")))))))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))) (DoLet false false (PVar "written") (EApp (EVar "runAsync") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "observed") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "observed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EDictApp "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EVar "n")))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "yieldSteps" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Unit"))))
(DFunDef false "yieldSteps" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (ELit LUnit)) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "yieldSteps") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTest false "continuous writable progress yields to cancellation" (EBlock (DoLet false false (PVar "opts") (ERecordCreate "SpawnOptions" ((fa "argv" (EListLit (ELit (LString "-c")) (ELit (LString "cat >/dev/null")))) (fa "cwd" (ELit (LString "/tmp"))) (fa "env" (EListLit)) (fa "stdin" (EVar "Piped")) (fa "stdout" (EVar "Null")) (fa "stderr" (EVar "Null")) (fa "group" (EVar "SameGroup"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (EVar "started") (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "bytes") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 10000000))) (ELit (LString "x"))))) (DoLet false false (PVar "cancelTask") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "yieldSteps") (ELit (LInt 30)))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "cancel") (EVar "token"))))))) (DoLet false false (PVar "writing") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawn") (EVar "cancelTask"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "p")) (EVar "bytes")) (EVar "deadline")) (EVar "token"))))) (DoLet false false (PVar "written") (EApp (EVar "runAsync") (EVar "writing"))) (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "written") (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "<" (EVar "n") (ELit (LInt 10000000))))) (arm PWild () (EVar "False")))))) (arm PWild () (EVar "False")))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "drainLaunch" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Bool")))))
(DFunDef false "drainLaunch" (PWild (PLit (LInt 0))) (EVar "False"))
(DFunDef false "drainLaunch" ((PVar "ticket") (PVar "n")) (EMatch (EApp (EVar "abortStart") (EVar "ticket")) (arm (PCon "Ok" (PCon "LaunchAborted")) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchFailed" PWild)) () (EVar "True")) (arm (PCon "Ok" (PCon "LaunchPending")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm (PCon "Err" (PCon "ProcessBusy")) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "cleanupStart" (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "StartError") (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyApp (TyApp (TyCon "StartResult") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "LaunchTicket") (TyVar "p")))) (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyCon "Bool")))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "Started" (PVar "p"))) (PVar "deadline")) (EBlock (DoLet false false (PVar "closed") (EApp (EVar "closeStdin") (EVar "p"))) (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoExpr (EMatch (ETuple (EVar "closed") (EVar "exited") (EVar "disposed")) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" (PCon "ChildExited" PWild)) (PCon "Ok" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchCleanupPending" (PVar "ticket") PWild))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartCancelled" (PCon "LaunchCleanupPending" (PVar "ticket") PWild))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartCleanupPending" PWild (PVar "ticket"))) PWild) (EApp (EApp (EVar "drainLaunch") (EVar "ticket")) (ELit (LInt 400))))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartTimedOut" (PCon "LaunchStopped"))) PWild) (EVar "True"))
(DFunDef false "cleanupStart" ((PCon "Ok" (PCon "StartCancelled" (PCon "LaunchStopped"))) PWild) (EVar "True"))
(DFunDef false "cleanupStart" ((PCon "Err" (PCon "StartRejected" PWild)) PWild) (EVar "True"))
(DFunDef false "cleanupStart" (PWild PWild) (EVar "False"))
(DTest false "partial launch outcomes release their owners" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "started") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "cleanedStarted") (EApp (EApp (EVar "cleanupStart") (EVar "started")) (EVar "deadline"))) (DoLet false false (PVar "timed") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "cancelled") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartCancelled") (EApp (EApp (EVar "LaunchCleanupPending") (EVar "ticket")) (EVar "None"))))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "rejected") (EMatch (EApp (EApp (EVar "submit") (ELit (LString "/bin/true"))) (EVar "options")) (arm (PCon "Ok" (PVar "ticket")) () (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EApp (EVar "StartCleanupPending") (EVar "ProcessBusy")) (EVar "ticket")))) (EVar "deadline"))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoLet false false (PVar "stopped") (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Ok") (EApp (EVar "StartTimedOut") (EVar "LaunchStopped")))) (EVar "deadline"))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "cleanupStart") (EApp (EVar "Err") (EApp (EVar "StartRejected") (EVar "ProcessBusy")))) (EVar "deadline"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "True") (EVar "True") (EVar "True") (EVar "True") (EVar "True"))) (EListLit (EVar "cleanedStarted") (EVar "timed") (EVar "cancelled") (EVar "rejected") (EVar "stopped") (EVar "refused"))))))
(DTest false "a backpressured worker does not prevent another worker or status progress" (EBlock (DoLet false false (PVar "stalled") (EApp (EVar "pipedOptions") (EListLit (ELit (LString "-c")) (ELit (LString "sleep 0.3; wc -c"))))) (DoLet false false (PVar "echo") (EApp (EVar "pipedOptions") (EListLit))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "first") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stalled")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "second") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/cat"))) (EVar "echo")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "result") (EMatch (ETuple (EVar "first") (EVar "second")) (arm (PTuple (PCon "Ok" (PCon "Started" (PVar "a"))) (PCon "Ok" (PCon "Started" (PVar "b")))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "progress") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "status") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "offset") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "writing") (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "a")) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 1000000))) (ELit (LString "x"))))) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "outcome")) (EApp (EVar "liftIO") (ELam (PWild) (EMatch (EVar "outcome") (arm (PCon "Ok" (PCon "WriteCancelled" (PVar "n"))) () (EApp (EApp (EVar "$setRef") (EVar "offset")) (EVar "n"))) (arm PWild () (ELit LUnit)))))))) (DoLet false false (PVar "concurrent") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawn") (EVar "writing"))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawn") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 20))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "status")) (EVar "True")))))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EVar "writeUntil") (EVar "b")) (EApp (EVar "encodeUtf8") (ELit (LString "ready")))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (ELam ((PVar "sent")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "b")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (ELam ((PVar "received")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 100))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "progress")) (EBinOp "&&" (EUnOp "!" (EVar "status")) (EMatch (ETuple (EVar "sent") (EVar "received")) (arm (PTuple (PCon "Ok" (PCon "Written" (PLit (LInt 5)))) (PCon "Ok" (PCon "Read" (PVar "bytes")))) () (EBinOp "==" (EApp (EVar "decodeUtf8") (EVar "bytes")) (EApp (EVar "Some") (ELit (LString "ready"))))) (arm PWild () (EVar "False")))))) (DoExpr (EApp (EVar "cancel") (EVar "token"))))))))))))))))) (DoExpr (EApp (EVar "runAsync") (EVar "concurrent"))) (DoLet false false (PVar "closedA") (EApp (EVar "closeStdin") (EVar "a"))) (DoLet false false (PVar "closedB") (EApp (EVar "closeStdin") (EVar "b"))) (DoLet false false (PVar "observed") (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "a")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exitedA") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "a")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "exitedB") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "b")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposedA") (EApp (EVar "dispose") (EVar "a"))) (DoLet false false (PVar "disposedB") (EApp (EVar "dispose") (EVar "b"))) (DoExpr (EMatch (ETuple (EVar "observed") (EVar "exitedA") (EVar "exitedB") (EVar "disposedA") (EVar "disposedB") (EVar "closedA") (EVar "closedB")) (arm (PTuple (PCon "Ok" (PCon "Read" (PVar "count"))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EUnOp "!" (EVar "progress")) (EUnOp "!" (EVar "status"))) (EBinOp ">" (EUnOp "!" (EVar "offset")) (ELit (LInt 0)))) (EBinOp "<" (EUnOp "!" (EVar "offset")) (ELit (LInt 1000000)))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "decodeUtf8") (EDictApp "count"))) (EApp (EVar "Some") (EApp (EVar "intToString") (EUnOp "!" (EVar "offset"))))))) (arm PWild () (EVar "False")))))) (arm PWild () (EBlock (DoLet false false (PVar "cleanupDeadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false PWild (EApp (EApp (EVar "cleanupStart") (EVar "first")) (EVar "cleanupDeadline"))) (DoLet false false PWild (EApp (EApp (EVar "cleanupStart") (EVar "second")) (EVar "cleanupDeadline"))) (DoExpr (EVar "False")))))) (DoExpr (EApp (EVar "expectTrue") (EVar "result")))))
(DTypeSig false "sleeper" (TyCon "SpawnOptions"))
(DFunDef false "sleeper" () (ERecordUpdate (EVar "options") ((fa "argv" (EListLit (ELit (LString "30")))))))
(DTypeSig false "boundMs" (TyCon "Int"))
(DFunDef false "boundMs" () (ELit (LInt 5000)))
(DTypeSig false "deadlineIn" (TyFun (TyCon "Int") (TyEffect ("Clock") (Some "e") (TyApp (TyCon "Deadline") (TyRow ("Clock") (Some "e"))))))
(DFunDef false "deadlineIn" ((PVar "ms")) (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (EVar "ms")))))
(DTypeSig false "reapAfterStop" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyEffect ("Clock" (atom "Exec" (name "p"))) None (TyCon "Unit")))))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Stopped" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" (PWild (PCon "Ok" (PCon "Killed" PWild))) (ELit LUnit))
(DFunDef false "reapAfterStop" ((PVar "p") PWild) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child may already be gone"))) (EApp (EApp (EVar "signal") (EVar "p")) (EVar "Kill")))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the wait only reaps; dispose reports whether the child ended"))) (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (EApp (EVar "newCancelToken") (ELit LUnit))))))))
(DTypeSig false "stopAndDispose" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Deadline") (TyRow ("Clock" (atom "Exec" (name "p"))) (Some "e"))) (TyEffect ("Clock" (atom "Exec" (name "p"))) (Some "e") (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "StopResult")) (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "Unit"))))))))
(DFunDef false "stopAndDispose" ((PVar "p") (PVar "graceMs") (PVar "deadline")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonic") (ELit LUnit))) (DoLet false false (PVar "stopped") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (EVar "graceMs"))) (EVar "deadline")))) (DoLet false false (PVar "ms") (EApp (EVar "floatToInt") (EBinOp "*" (EBinOp "-" (EApp (EVar "monotonic") (ELit LUnit)) (EVar "t0")) (ELit (LFloat 1000.0))))) (DoExpr (EApp (EApp (EVar "reapAfterStop") (EVar "p")) (EVar "stopped"))) (DoExpr (ETuple (EVar "stopped") (EVar "ms") (EApp (EVar "dispose") (EVar "p"))))))
(DTypeSig false "stopSleeper" (TyFun (TyCon "Int") (TyEffect ("Clock" (atom "Exec" "/bin/sleep")) None (TyApp (TyCon "Option") (TyCon "StopResult")))))
(DFunDef false "stopSleeper" ((PVar "graceMs")) (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sleep"))) (EVar "sleeper")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EVar "deadline")) (arm (PTuple (PCon "Ok" (PVar "result")) PWild (PCon "Ok" PWild)) () (EApp (EVar "Some") (EVar "result"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))))
(DTest false "terminate on a disposed handle is ProcessClosed" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoExpr (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "options")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoLet false false (PVar "disposed") (EApp (EVar "dispose") (EVar "p"))) (DoLet false false (PVar "stopped") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 100)))) (EVar "deadline")))) (DoExpr (EApp (EVar "expectTrue") (EMatch (ETuple (EVar "exited") (EVar "disposed") (EVar "stopped")) (arm (PTuple (PCon "Ok" (PCon "ChildExited" PWild)) (PCon "Ok" PWild) (PCon "Err" (PCon "ProcessClosed"))) () (EVar "True")) (arm PWild () (EVar "False"))))))) (arm PWild () (EApp (EVar "expectTrue") (EVar "False")))))))
(DTest false "a child that honours Terminate within grace is Stopped" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 2000))) (arm (PCon "Some" (PCon "Stopped" (PCon "Signalled" PWild PWild))) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTest false "zero grace goes straight to Kill" (EApp (EVar "expectTrue") (EMatch (EApp (EVar "stopSleeper") (ELit (LInt 0))) (arm (PCon "Some" (PCon "Killed" PWild)) () (EVar "True")) (arm PWild () (EVar "False")))))
(DTypeSig false "stubborn" (TyCon "SpawnOptions"))
(DFunDef false "stubborn" () (ERecordUpdate (EVar "options") ((fa "argv" (EListLit (ELit (LString "-c")) (ELit (LString "trap '' TERM; echo ready; exec sleep 30")))) (fa "stdout" (EVar "Piped")) (fa "group" (EVar "OwnGroup")))))
(DTypeSig false "stopStubborn" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyEffect ("Clock" (atom "Exec" "/bin/sh")) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "StopResult") (TyCon "Int"))))))
(DFunDef false "stopStubborn" ((PTuple (PVar "deadlineMs") (PVar "graceMs"))) (EBlock (DoLet false false (PVar "start") (EApp (EVar "deadlineIn") (EVar "boundMs"))) (DoExpr (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "stubborn")) (EVar "start")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EApp (EVar "readUntil") (EVar "p")) (EVar "ChildStdout")) (ELit (LInt 100))) (EVar "start")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Read" PWild)) () (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (EVar "graceMs")) (EApp (EVar "deadlineIn") (EVar "deadlineMs"))) (arm (PTuple (PCon "Ok" (PCon "KillTimedOut")) (PVar "ms") PWild) () (EApp (EVar "Ok") (ETuple (EVar "KillTimedOut") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Ok" PWild)) () (EApp (EVar "Ok") (ETuple (EVar "result") (EVar "ms")))) (arm (PTuple (PCon "Ok" (PVar "result")) (PVar "ms") (PCon "Err" PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "showResult") (EVar "result")))) (ELit (LString " after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString " ms, then dispose failed"))))) (arm (PTuple (PCon "Err" PWild) PWild PWild) () (EApp (EVar "Err") (ELit (LString "the stop answered an error")))))) (arm PWild () (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EVar "stopAndDispose") (EVar "p")) (ELit (LInt 0))) (EApp (EVar "deadlineIn") (EVar "boundMs"))) (arm (PTuple PWild PWild (PVar "disposed")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is being abandoned"))) (EVar "disposed"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the child never reported ready within ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "boundMs")))) (ELit (LString " ms"))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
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
(DFunDef false "drainShell" ((PVar "script") (PVar "limit") (PVar "ms") (PVar "prepare")) (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "argv" (EListLit (ELit (LString "-c")) (EVar "script"))) (fa "stdout" (EVar "Piped"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (EVar "ms"))))) (DoExpr (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "drained") (EApp (EVar "runAsync") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawn") (EApp (EVar "prepare") (EVar "token")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "limit")) (EVar "deadline")) (EVar "token")))))) (DoLet false false (PVar "later") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is killed only to clean up"))) (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "terminateUntil") (EVar "p")) (EApp (EVar "millis") (ELit (LInt 0)))) (EVar "later"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EVar "drained"))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start"))))))))
(DTest false "a launch into a missing directory names it" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "cwd" (ELit (LString "/medaka-no-such-dir")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "could not start the program: entering its working directory failed (chdir /medaka-no-such-dir): no such file or directory"))) (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/true"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "display") (EVar "e"))) (arm (PCon "Ok" PWild) () (ELit (LString "the launch did not fail"))))))))
(DTest false "a launch carries many arguments, many variables and a long argument" (EBlock (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 5000)))))) (DoLet false false (PVar "script") (ELit (LString "[ $# -eq 301 ] && [ ${#1} -eq 100000 ] && [ \"$V299\" = y ]"))) (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "argv" (EBinOp "++" (EListLit (ELit (LString "-c")) (EVar "script") (ELit (LString "sh")) (EApp (EApp (EVar "repeat") (ELit (LInt 100000))) (ELit (LString "x")))) (EApp (EApp (EVar "replicate") (ELit (LInt 300))) (ELit (LString "a"))))) (fa "env" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "V")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))) (ELit (LString "y"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) false)))))) (DoLet false false (PVar "result") (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "exited") (EApp (EVar "runAsync") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EApp (EVar "newCancelToken") (ELit LUnit))))) (DoExpr (EMatch (EApp (EVar "dispose") (EVar "p")) (arm (PCon "Ok" PWild) () (EApp (EMethodRef "debug") (EVar "exited"))) (arm (PCon "Err" (PVar "e")) () (EBinOp "++" (EBinOp "++" (ELit (LString "dispose failed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "e")))) (ELit (LString "")))))))) (arm (PCon "Ok" PWild) () (ELit (LString "the launch ended without a child"))) (arm (PCon "Err" (PVar "e")) () (EApp (EMethodRef "debug") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "debug") (EAnnot (EApp (EVar "Ok") (EApp (EVar "ChildExited") (EApp (EVar "Exited") (ELit (LInt 0))))) (TyApp (TyApp (TyCon "Result") (TyCon "ProcessError")) (TyCon "WaitResult"))))) (EVar "result")))))
(DTypeSig false "drainedText" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DrainResult")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "drainedText" ((PVar "r")) (ELetGroup ((lgb "text" (clause ((PVar "b")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "identity")) (EApp (EVar "decodeUtf8") (EVar "b")))))) (EMatch (EVar "r") (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "Drained ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainLimited" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainLimited ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainTimedOut" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainTimedOut ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Ok" (PCon "DrainCancelled" (PVar "b"))) () (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "DrainCancelled ")) (EApp (EVar "$core.display") (EApp (EVar "text") (EVar "b")))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))))))
(DTest false "a drain reads a stream to its end" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "Drained hello world")))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))))))
(DTest false "a drain keeps exactly the limit, and says so only when the child wrote more" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "Drained hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited hello"))) (EApp (EVar "Ok") (ELit (LString "DrainLimited "))) (EApp (EVar "Ok") (ELit (LString "Drained "))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello; printf ' world'"))) (EApp (EVar "Some") (ELit (LInt 5)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf hello"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "true"))) (EApp (EVar "Some") (ELit (LInt 0)))) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))))))
(DTest false "a drain of more than one read's worth answers every byte" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 200005)))) (EMatch (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "head -c 200005 /dev/zero"))) (EVar "None")) (ELit (LInt 5000))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit)))) (arm (PCon "Ok" (PCon "Drained" (PVar "b"))) () (EApp (EVar "Ok") (EApp (EVar "B.length") (EVar "b")))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EMethodRef "debug") (EVar "other")))))))
(DTest false "a drain stopped by its deadline or its token answers what it had read" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Ok") (ELit (LString "DrainTimedOut ab"))) (EApp (EVar "Ok") (ELit (LString "DrainCancelled ab"))))) (EListLit (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 300))) (ELam (PWild) (EApp (EMethodRef "deferPure") (ELit LUnit))))) (EApp (EVar "drainedText") (EApp (EApp (EApp (EApp (EVar "drainShell") (ELit (LString "printf ab; exec sleep 5"))) (EVar "None")) (ELit (LInt 5000))) (ELam ((PVar "token")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "sleep") (EApp (EVar "millis") (ELit (LInt 200))))) (ELam (PWild) (EApp (EVar "liftIO") (ELam (PWild) (EApp (EVar "cancel") (EVar "token"))))))))))))
(DTest false "draining both streams in tasks of their own collects a child that fills both" (EBlock (DoLet false false (PVar "opts") (ERecordUpdate (EVar "options") ((fa "argv" (EListLit (ELit (LString "-c")) (ELit (LString "head -c 200000 /dev/zero; head -c 150000 /dev/zero >&2")))) (fa "stdout" (EVar "Piped")) (fa "stderr" (EVar "Piped"))))) (DoLet false false (PVar "deadline") (EApp (EVar "runAsync") (EApp (EVar "after") (EApp (EVar "millis") (ELit (LInt 10000)))))) (DoLet false false (PVar "token") (EApp (EVar "newCancelToken") (ELit LUnit))) (DoLet false false (PVar "collected") (EMatch (EApp (EVar "runAsync") (EApp (EApp (EApp (EApp (EVar "startUntil") (ELit (LString "/bin/sh"))) (EVar "opts")) (EVar "deadline")) (EVar "token"))) (arm (PCon "Ok" (PCon "Started" (PVar "p"))) () (EBlock (DoLet false false (PVar "run") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStdout")) (EVar "None")) (EVar "deadline")) (EVar "token")))) (ELam ((PVar "outTask")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "spawnTask") (EApp (EApp (EApp (EApp (EApp (EVar "drainUntil") (EVar "p")) (EVar "ChildStderr")) (EVar "None")) (EVar "deadline")) (EVar "token")))) (ELam ((PVar "errTask")) (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EApp (EVar "waitUntil") (EVar "p")) (EVar "deadline")) (EVar "token"))) (ELam ((PVar "ended")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "outTask"))) (ELam ((PVar "out")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "await") (EVar "errTask"))) (ELam ((PVar "err")) (EApp (EMethodRef "deferPure") (ETuple (EVar "ended") (EVar "out") (EVar "err")))))))))))))) (DoLet false false (PVar "answer") (EApp (EVar "runAsync") (EVar "run"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "the child is already collected"))) (EApp (EVar "dispose") (EVar "p")))) (DoExpr (EMatch (EVar "answer") (arm (PTuple (PCon "Ok" (PCon "ChildExited" (PCon "Exited" (PLit (LInt 0))))) (PCon "Ok" (PCon "Drained" (PVar "out"))) (PCon "Ok" (PCon "Drained" (PVar "err")))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "B.length") (EVar "out")) (EApp (EVar "B.length") (EVar "err"))))) (arm (PVar "other") () (EApp (EVar "Err") (EApp (EMethodRef "debug") (EVar "other")))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "the child did not start")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LInt 200000)) (ELit (LInt 150000))))) (EVar "collected")))))
